defmodule Tymeslot.Auth.LoginBurstAlertTest do
  @moduledoc """
  A credential-stuffing run through the sign-in itself, up to the alert email
  the operator is sent.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Auth.Authentication
  alias Tymeslot.Security.Password
  alias Tymeslot.Workers.EmailWorker

  @ip "203.0.113.7"

  setup do
    with_scoped_config(:tymeslot,
      admin_alerts_enabled: true,
      admin_alert_email: "operator@example.com"
    )
  end

  defp sign_in(email, ip \\ @ip) do
    assert {:error, _reason, _message} =
             Authentication.authenticate_user(email, "WrongPass123!", ip: ip)
  end

  defp alert_jobs do
    [worker: EmailWorker]
    |> all_enqueued()
    |> Enum.filter(&(&1.args["action"] == "send_admin_alert"))
  end

  test "failed sign-ins for many addresses from one source send the operator one email" do
    for n <- 1..10, do: sign_in("person#{n}@example.com")
    assert alert_jobs() == []

    for n <- 11..30, do: sign_in("person#{n}@example.com")

    assert [%{args: args}] = alert_jobs()
    assert args["recipient"] == "operator@example.com"
    assert args["category"] == "Security"
    assert args["severity"] == "warning"
    assert args["message"] =~ "more than 10 different email addresses from 203.0.113.0/24"
    refute inspect(args) =~ @ip
    refute inspect(args) =~ ~r/person\d/
  end

  test "failed sign-ins for one account from many sources send the operator one email" do
    user = insert(:user, password_hash: Password.hash_password("ValidPass123!"))

    for n <- 1..5, do: sign_in(user.email, "198.51.100.#{n}")
    assert alert_jobs() == []

    for n <- 6..12, do: sign_in(user.email, "198.51.100.#{n}")

    assert [%{args: args}] = alert_jobs()
    assert args["message"] =~ "from more than 5 different sources"
    assert args["metadata"]["user_id"] == user.id
    refute inspect(args) =~ user.email
  end

  test "a sign-in the rate limiter refused counts towards the alert" do
    with_scoped_config(:tymeslot, :security_event_bursts,
      failed_logins_by_source: [threshold: 50]
    )

    for n <- 1..50, do: sign_in("person#{n}@example.com")
    assert alert_jobs() == []

    assert {:error, :rate_limited, _message} =
             Authentication.authenticate_user("person51@example.com", "WrongPass123!", ip: @ip)

    assert [%{args: args}] = alert_jobs()
    assert args["message"] =~ "more than 50 different email addresses"
  end

  test "a person mistyping their own password alerts nobody" do
    for _n <- 1..12, do: sign_in("person@example.com")

    assert alert_jobs() == []
  end
end
