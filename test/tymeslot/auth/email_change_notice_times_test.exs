defmodule Tymeslot.Auth.EmailChangeNoticeTimesTest do
  @moduledoc """
  The mails about an email change ask their reader whether it was theirs, so
  they name the moment it was requested or made, in the reader's own time
  zone, however long the mail waited to be sent.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag :emails
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Auth.EmailChange
  alias Tymeslot.Emails.EmailScheduler.LinkArg
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Workers.EmailWorker

  # 09:30 UTC is 18:30 in Tokyo.
  @happened_at ~U[2026-11-13 09:30:00.000000Z]
  @new_email "moved@example.com"

  setup do
    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    user = insert(:user, locale: "de")
    insert(:profile, user: user, timezone: "Asia/Tokyo")
    {:ok, _user, _message} = EmailChange.request_email_change(user, @new_email, "Password123!")

    %{user: user}
  end

  test "the notice to the current address names the time of the request", %{user: user} do
    send_an_hour_late("send_email_change_notification")

    assert_received {:email, email}
    assert [{_name, address}] = email.to
    assert address == user.email
    assert_dated(email)
  end

  test "the confirmations name the time of the change" do
    [verification] = jobs("send_email_change_verification")
    {:ok, url} = LinkArg.fetch(verification.args, "verification_url")
    token = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    {:ok, _user, _message} = EmailChange.verify_email_change(token)

    send_an_hour_late("send_email_change_confirmations")

    assert_received {:email, to_old_address}
    assert_received {:email, to_new_address}
    assert_dated(to_old_address)
    assert_dated(to_new_address)
  end

  defp jobs(action), do: all_enqueued(worker: EmailWorker, args: %{"action" => action})

  defp send_an_hour_late(action) do
    [job] = jobs(action)
    freeze_clock(DateTime.add(@happened_at, 1, :hour))
    assert :ok = EmailWorker.perform(%{job | inserted_at: @happened_at})
  end

  defp assert_dated(email) do
    for body <- [email.html_body, email.text_body] do
      assert body =~ "18:30"
      refute body =~ "19:30"
    end
  end
end
