defmodule TymeslotWeb.VerificationEmailNotSentTest do
  @moduledoc """
  The verify-email screen after a social sign-in to an unverified account
  whose verification email did not go out: it says so, on a reload too, and
  its resend tells the visitor how it went.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :auth
  @moduletag :controllers
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Phoenix.LiveViewTest
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.Test.OAuthProviderStub

  alias Ecto.Changeset
  alias Phoenix.Flash
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker

  @not_sent "[data-testid='verification-email-not-sent']"

  setup :setup_providers

  test "says so to an unverified account over its limit, until a resend goes out" do
    user =
      insert(:user,
        email: "limited@example.com",
        provider: "github",
        github_user_id: "6201",
        password_hash: nil,
        verified_at: nil
      )

    for _i <- 1..5, do: RateLimiter.check(:verification_user, user.id)
    stub_github(%{"id" => 6201, "email" => nil}, [])

    conn = sign_in(build_conn(), "github")
    assert redirected_to(conn) == "/auth/verify-email"
    assert [] = all_enqueued(worker: EmailWorker)

    # A reload keeps it, with the toast gone.
    for _visit <- 1..2 do
      {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
      assert_not_sent(view, "limited@example.com")
    end

    {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
    view |> element("button[phx-click='resend_verification']") |> render_click()

    # Still over the limit: the resend says so rather than claiming success.
    assert has_element?(view, "#app-flash-group-error", "verification emails per hour")
    assert_not_sent(view, "limited@example.com")
    assert [] = all_enqueued(worker: EmailWorker)

    RateLimiter.clear_bucket("email_verification:user:#{user.id}:1h")
    {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
    view |> element("button[phx-click='resend_verification']") |> render_click()

    # In place of the address that would deny the email again after Back and a reload.
    %{proxy: {ref, topic, _pid}} = view
    assert_receive {^ref, {:patch, ^topic, %{kind: :replace}}}
    resent = ~p"/auth/verify-email?resent=1"
    assert_sent(view, "limited@example.com")
    assert_enqueued(worker: EmailWorker, args: %{"user_id" => user.id})

    {:ok, view, _html} = live(recycle(conn), resent)
    assert_sent(view, "limited@example.com")
  end

  test "says so when the email could not be queued, on the way in and on a resend" do
    insert(:user,
      email: "unqueued@example.com",
      provider: "github",
      github_user_id: "6202",
      password_hash: nil,
      verified_at: nil
    )

    stub_github(%{"id" => 6202, "email" => nil}, [])
    JobRefusal.refuse_inserts(JobRefusal.action("send_email_verification"))

    capture_log(fn ->
      conn = sign_in(build_conn(), "github")
      assert redirected_to(conn) == "/auth/verify-email"

      assert Flash.get(conn.assigns.flash, :error) =~
               "We could not send a new verification link"

      {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
      assert_not_sent(view, "unqueued@example.com")

      view |> element("button[phx-click='resend_verification']") |> render_click()

      assert has_element?(
               view,
               "#app-flash-group-error",
               "We couldn't send you a verification email"
             )

      assert_not_sent(view, "unqueued@example.com")
    end)

    assert [] = all_enqueued(worker: EmailWorker)
  end

  test "sends an account verified on another device since to sign in" do
    user =
      insert(:user,
        email: "verified-since@example.com",
        provider: "github",
        github_user_id: "6203",
        password_hash: nil,
        verified_at: nil
      )

    for _i <- 1..5, do: RateLimiter.check(:verification_user, user.id)
    stub_github(%{"id" => 6203, "email" => nil}, [])
    conn = sign_in(build_conn(), "github")
    {:ok, view, _html} = live(recycle(conn), ~p"/auth/verify-email")
    assert_not_sent(view, "verified-since@example.com")

    user |> Changeset.change(verified_at: DateTime.utc_now(:second)) |> Repo.update!()
    view |> element("button[phx-click='resend_verification']") |> render_click()

    assert_patch(view, ~p"/auth/login")
    assert render(view) =~ "Your email has been successfully verified!"
    assert [] = all_enqueued(worker: EmailWorker)
  end

  defp assert_not_sent(view, email) do
    assert has_element?(view, @not_sent, "We couldn't send you a verification email")
    refute has_element?(view, "#auth-live p", "We've just sent you a verification email")
    refute has_element?(view, "#auth-live p", email)
  end

  defp assert_sent(view, email) do
    refute has_element?(view, @not_sent)
    assert has_element?(view, "#auth-live p", "We've just sent you a verification email")
    assert has_element?(view, "#auth-live p", email)
  end
end
