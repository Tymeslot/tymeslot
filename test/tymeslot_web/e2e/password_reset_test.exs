defmodule TymeslotWeb.E2E.PasswordResetTest do
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :auth
  @moduletag sync: :browser

  import Mox, only: [verify_on_exit!: 1]

  setup :verify_on_exit!

  # Override the default stub to capture the reset URL before the Oban job
  # delivers it. The plaintext token is only available at generation time:
  # the DB stores only a hash, so we cannot recover it from there.
  setup do
    test_pid = self()

    Mox.expect(Tymeslot.EmailServiceMock, :send_password_reset, 1, fn _user, reset_url ->
      send(test_pid, {:password_reset_url, reset_url})
      {:ok, :sent}
    end)

    :ok
  end

  test "user can request password reset, set new password, and log in", %{conn: conn} do
    user = create_onboarded_user()

    {conn, token} = request_reset(conn, user)

    # Visit the reset password form with the plaintext token
    new_password = "NewSecurePass123!"

    conn =
      conn
      |> visit("/auth/reset-password/#{token}")
      |> wait_for_live()
      |> fill_field("#password-input", new_password)
      |> fill_field("#confirm-password-input", new_password)
      |> click("button[type='submit']")

    # Should show success page with a "Log In" button
    assert_has(conn, "button", text: "Log In")

    # Log in with the new password
    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> fill_field("input[name='email']", user.email)
    |> fill_field("#password-input", new_password)
    |> click("button[type='submit']")
    |> wait_for_dashboard()
  end

  # A refused submit patches the form with the server's own, always empty,
  # passwords. Both typed ones have to survive that, so that only the wrong one
  # needs typing again.
  test "a refused new password keeps both fields as typed", %{conn: conn} do
    user = create_onboarded_user()
    {conn, token} = request_reset(conn, user)

    conn =
      conn
      |> visit("/auth/reset-password/#{token}")
      |> wait_for_live()
      |> fill_field("#password-input", "NewSecurePass123!")
      |> fill_field("#confirm-password-input", "NewSecurePass124!")
      |> click("button[type='submit']")
      |> assert_has("#reset-confirm-password-toggle-container", text: "match")

    assert field_value(conn, "#password-input") == "NewSecurePass123!"
    assert field_value(conn, "#confirm-password-input") == "NewSecurePass124!"

    conn
    |> fill_field("#confirm-password-input", "NewSecurePass123!")
    |> click("button[type='submit']")
    |> assert_has("button", text: "Log In")
  end

  defp field_value(conn, selector),
    do: evaluate_script(conn, "return document.querySelector('#{selector}').value")

  # Asks for a reset link as the user would and returns the token it carries.
  defp request_reset(conn, user) do
    # Request password reset
    conn =
      conn
      |> visit("/auth/login")
      |> wait_for_live()
      |> click("button[phx-value-to='reset_password']")
      |> fill_field("input[name='email']", user.email)
      |> click("button[type='submit']")

    # Should show confirmation
    assert_has(conn, "a[href='/auth/login']")

    # Drain the Oban :emails queue to trigger the mock and capture the reset URL.
    # The job is inserted synchronously during the HTTP request, so it is
    # guaranteed to be in the queue by the time the confirmation shows.
    Oban.drain_queue(queue: :emails)

    assert_receive {:password_reset_url, reset_url}, 2_000
    "/auth/reset-password/" <> token = URI.parse(reset_url).path

    {conn, token}
  end
end
