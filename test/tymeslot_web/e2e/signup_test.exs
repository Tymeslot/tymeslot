defmodule TymeslotWeb.E2E.SignupTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Auth.Verification
  alias Tymeslot.Onboarding
  alias Tymeslot.Profiles
  alias Tymeslot.Repo

  @moduletag :e2e
  @moduletag :auth
  @moduletag sync: :browser

  test "user can sign up, verify email, and reach dashboard", %{conn: conn} do
    email = "e2e-signup-#{System.unique_integer([:positive])}@example.com"

    # Sign up
    conn =
      conn
      |> visit("/auth/signup")
      |> wait_for_live()
      |> fill_field("input[name='user[email]']", email)
      |> fill_field("#password-input", default_password())
      |> click("button[type='submit']")

    # Should land on verify-email page: wait for the "Back to Login" button
    # (unique to the verify-email page; the signup page also has a login button but
    # with text "Log in", not "Back to Login")
    conn = assert_has(conn, "button", text: "Back to Login")

    # Verify programmatically with a freshly issued link token (simulating
    # clicking the email link)
    user = Repo.get_by!(UserSchema, email: email)
    {:ok, _user, token} = Verification.issue_verification_token(user.id)
    {:ok, _user} = Verification.verify_user(token)

    # Mark onboarding complete so we can reach dashboard
    Onboarding.mark_onboarding_complete(user)
    Profiles.get_or_create_profile(user.id)

    # Log in with the new account
    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> fill_field("input[name='email']", email)
    |> fill_field("#password-input", default_password())
    |> click("button[type='submit']")
    |> wait_for_dashboard()
    |> assert_has("#dashboard-root")
  end

  # Leaving the address field has the server check it and patch the form with
  # its own, always empty, password. The typed one has to survive that.
  test "correcting the address keeps the password already typed", %{conn: conn} do
    email = "e2e-signup-#{System.unique_integer([:positive])}@example.com"

    conn =
      conn
      |> visit("/auth/signup")
      |> wait_for_live()
      |> fill_field("input[name='user[email]']", "not-an-email")
      |> assert_has("#signup-form", text: "Email format is invalid")
      |> fill_field("#password-input", default_password())
      |> fill_field("input[name='user[email]']", email)
      |> refute_has("#signup-form", text: "Email format is invalid")

    assert evaluate_script(conn, "return document.querySelector('#password-input').value") ==
             default_password()

    conn
    |> click("button[type='submit']")
    |> assert_has("button", text: "Back to Login")

    assert Repo.get_by(UserSchema, email: email)
  end

  test "signup page fits the narrowest supported viewport", %{conn: conn} do
    conn
    |> resize_to_mobile()
    |> visit("/auth/signup")
    |> wait_for_live()
    |> assert_has("input[name='user[email]']")
    |> assert_no_horizontal_overflow("signup page at 320px")
  end
end
