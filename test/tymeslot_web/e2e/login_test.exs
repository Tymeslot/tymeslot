defmodule TymeslotWeb.E2E.LoginTest do
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :auth
  @moduletag sync: :browser

  test "user can log in with valid credentials", %{conn: conn} do
    user = create_onboarded_user()

    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> fill_field("input[name='email']", user.email)
    |> fill_field("#password-input", default_password())
    |> click("button[type='submit']")
    |> wait_for_dashboard()
    |> assert_path("/dashboard")
  end

  # Leaving the address field has the server check it and patch the form. The
  # server never knows the password, so that patch must leave the field alone.
  test "correcting the address keeps the password already typed", %{conn: conn} do
    user = create_onboarded_user()

    conn =
      conn
      |> visit("/auth/login")
      |> wait_for_live()
      |> fill_field("input[name='email']", "")
      |> assert_has("#email-error", text: "Email is required")
      |> fill_field("#password-input", default_password())
      |> fill_field("input[name='email']", user.email)
      |> refute_attached("#email-error")

    assert evaluate_script(conn, "return document.querySelector('#password-input').value") ==
             default_password()

    conn
    |> click("button[type='submit']")
    |> wait_for_dashboard()
    |> assert_path("/dashboard")
  end

  # The session controller refuses the password and redirects back with the
  # generic message, which names neither the email nor the password as wrong,
  # in the app layout flash group's error toast (`#app-flash-group-error`).
  test "login with invalid credentials shows error", %{conn: conn} do
    user = create_onboarded_user()

    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> fill_field("input[name='email']", user.email)
    |> fill_field("#password-input", "WrongPassword99!")
    |> click("button[type='submit']")
    |> assert_has("#app-flash-group-error", text: "Invalid email or password.")
    |> assert_path("/auth/login")
  end

  # The login form leaves validation to the app (`novalidate`): an empty
  # submit reaches the server and comes back with the app's own message,
  # not the browser's bubble.
  test "an empty login is answered by the app's own message", %{conn: conn} do
    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> refute_attached("#app-flash-group-error")
    |> click("button[type='submit']")
    |> assert_has("#app-flash-group-error", text: "Please enter your email and password.")
    |> assert_path("/auth/login")
  end

  test "login page fits the narrowest supported viewport", %{conn: conn} do
    conn
    |> resize_to_mobile()
    |> visit("/auth/login")
    |> wait_for_live()
    |> assert_has("#password-input")
    |> assert_no_horizontal_overflow("login page at 320px")
  end
end
