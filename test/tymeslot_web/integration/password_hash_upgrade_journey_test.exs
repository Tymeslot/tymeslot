defmodule TymeslotWeb.Integration.PasswordHashUpgradeJourneyTest do
  @moduledoc """
  An account whose password is still hashed with bcrypt, as every account
  created before Argon2id is, moves to Argon2id through the pages its owner
  uses anyway, and nothing else about the account changes.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :auth

  import Swoosh.TestAssertions
  import Tymeslot.Factory

  alias Phoenix.Flash
  alias Tymeslot.Auth.UserTokenQueries
  alias Tymeslot.AuthTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token

  @password "ValidPassword123!"
  @new_password "BrandNewSecret456!"

  setup do
    now = DateTime.utc_now(:second)

    user =
      insert(:user,
        # The cost such accounts were created at in production.
        password_hash: Bcrypt.hash_pwd_salt(@password, log_rounds: 12),
        verified_at: now,
        onboarding_completed_at: now
      )

    %{user: user}
  end

  test "signing in upgrades the hash and leaves everything else as it was", %{user: user} do
    reset_token = Token.generate()
    {:ok, _user} = UserTokenQueries.set_reset_token(user, reset_token)
    before = Repo.reload!(user)

    first_browser = sign_in(user, @password)
    after_upgrade = Repo.reload!(user)
    second_browser = sign_in(user, @password)

    assert "$argon2id$" <> _rest = after_upgrade.password_hash
    assert Repo.reload!(user).password_hash == after_upgrade.password_hash

    # Neither the upgrade nor the sign-in after it ends the first session.
    assert html_response(get(first_browser, ~p"/dashboard/account"), 200)
    assert html_response(get(second_browser, ~p"/dashboard/account"), 200)

    # Only the hash and the sign-in time moved: a reset link already sent
    # still works, and no mail tells the owner of a change they did not make.
    moved = [:password_hash, :last_active_at]
    assert Map.drop(after_upgrade, moved) == Map.drop(before, moved)
    assert {:ok, view, _html} = live(build_conn(), ~p"/auth/reset-password/#{reset_token}")
    assert has_element?(view, "#new-password-form")
    assert_no_email_sent()
  end

  test "resetting a forgotten password upgrades the hash", %{user: user} do
    reset_token = Token.generate()
    {:ok, _user} = UserTokenQueries.set_reset_token(user, reset_token)
    {:ok, view, _html} = live(build_conn(), ~p"/auth/reset-password/#{reset_token}")

    view
    |> form("#new-password-form", %{
      "password" => @new_password,
      "password_confirmation" => @new_password
    })
    |> render_submit()

    assert_patch(view, ~p"/auth/password-reset-success")
    assert "$argon2id$" <> _rest = Repo.reload!(user).password_hash

    sign_in(user, @new_password)
    assert_refused(user, @password)
  end

  test "changing the password on the account page upgrades the hash", %{user: user} do
    # Signed in before Argon2id, so the page checks the bcrypt hash itself.
    browser = build_conn() |> init_test_session(%{}) |> AuthTestHelpers.log_in_user(user)
    {:ok, view, _html} = live(browser, ~p"/dashboard/account")
    view |> element("button", "Change Password") |> render_click()

    view
    |> form("#account-password-form", %{
      "password_form" => %{
        "current_password" => @password,
        "new_password" => @new_password,
        "new_password_confirmation" => @new_password
      }
    })
    |> render_submit()

    assert_redirect(view, ~p"/auth/login")
    assert "$argon2id$" <> _rest = Repo.reload!(user).password_hash

    sign_in(user, @new_password)
    assert_refused(user, @password)
  end

  # Signs in through the login form and returns the browser as it would make
  # its next request: carrying the session cookie the sign-in set.
  defp sign_in(user, password) do
    conn = post_login(user, password)

    assert redirected_to(conn) == ~p"/dashboard"
    assert Flash.get(conn.assigns.flash, :info) =~ "Login successful"

    recycle(conn)
  end

  defp assert_refused(user, password) do
    conn = post_login(user, password)

    assert redirected_to(conn) == ~p"/auth/login"
    refute get_session(conn, :user_token)
  end

  defp post_login(user, password),
    do: post(build_conn(), ~p"/auth/session", %{"email" => user.email, "password" => password})
end
