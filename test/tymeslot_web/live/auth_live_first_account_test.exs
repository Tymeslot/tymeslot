defmodule TymeslotWeb.AuthLiveFirstAccountTest do
  @moduledoc """
  The first sign-up on an install whose email goes nowhere, as the Docker quick
  start leaves it: from the sign-up form to a signed-in session, with no link to
  follow.
  """

  use TymeslotWeb.LiveCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers, only: [with_config: 3]
  import Tymeslot.Test.AdminBootstrapHelpers, only: [reopen_admin_bootstrap: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  setup :reopen_admin_bootstrap

  @credentials %{"email" => "owner@example.com", "password" => "ValidPassword123!"}

  test "is sent to log in, and can", %{conn: conn} do
    with_config(:tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Test)

    view = sign_up(conn)

    assert_patch(view, ~p"/auth/login")
    assert render(view) =~ "Account created successfully. You can now log in."

    signed_in = post(conn, ~p"/auth/session", @credentials)

    assert get_session(signed_in, :user_token)
  end

  test "is asked to verify its address when email is delivered", %{conn: conn} do
    with_config(:tymeslot, Tymeslot.Mailer, adapter: Swoosh.Adapters.Postmark)

    view = sign_up(conn)

    assert_patch(view, ~p"/auth/verify-email?signed_up=1")
    assert render(view) =~ "Please check your email"

    user = Repo.get_by!(UserSchema, email: @credentials["email"])
    assert user.is_admin
    refute user.verified_at
    assert_enqueued(worker: EmailWorker, args: %{"user_id" => user.id})
  end

  defp sign_up(conn) do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")
    view |> form("#signup-form", %{"user" => @credentials}) |> render_submit()
    view
  end
end
