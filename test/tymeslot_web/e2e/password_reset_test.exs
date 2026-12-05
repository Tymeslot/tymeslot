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
end
