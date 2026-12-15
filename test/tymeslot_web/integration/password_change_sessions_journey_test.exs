defmodule TymeslotWeb.Integration.PasswordChangeSessionsJourneyTest do
  @moduledoc """
  A new password signs the account out everywhere else: the account is
  signed in on two browsers, the password is replaced from one of them (on
  the account page) or from a third (through a reset link), and every other
  browser is locked out.

  Each browser signs in through the login form, so its socket topic is the
  one sign-in wrote into its session cookie rather than one recomputed by
  the code that revokes it, and "locked out" is observed as a visitor would
  meet it: the open page is told to disconnect, and the next page load is
  sent to the login page.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :auth

  import Tymeslot.Factory

  alias Phoenix.Socket.Broadcast
  alias Tymeslot.Auth.UserTokenQueries
  alias Tymeslot.Security.{Password, Token}
  alias TymeslotWeb.Endpoint

  @password "ValidPassword123!"
  @new_password "BrandNewSecret456!"

  setup do
    now = DateTime.utc_now(:second)

    user =
      insert(:user,
        password_hash: Password.hash_password(@password),
        verified_at: now,
        onboarding_completed_at: now
      )

    %{user: user}
  end

  test "changing the password on the account page signs out the other browser",
       %{user: user} do
    browser_a = sign_in(user.email, @password)
    browser_b = sign_in(user.email, @password)
    b_topic = live_socket_topic(browser_b)
    Endpoint.subscribe(b_topic)

    {:ok, view, _html} = live(browser_a, ~p"/dashboard/account")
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
    assert_receive %Broadcast{event: "disconnect", topic: ^b_topic}
    assert_signed_out(browser_b)
  end

  test "resetting the password from a reset link signs out every signed-in browser",
       %{user: user} do
    browsers = [sign_in(user.email, @password), sign_in(user.email, @password)]
    topics = Enum.map(browsers, &live_socket_topic/1)
    Enum.each(topics, &Endpoint.subscribe/1)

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

    for topic <- topics do
      assert_receive %Broadcast{event: "disconnect", topic: ^topic}
    end

    Enum.each(browsers, &assert_signed_out/1)
  end

  # Signs in through the login form and returns the browser as it would make
  # its next request: carrying the session cookie the sign-in set.
  defp sign_in(email, password) do
    conn = post(build_conn(), ~p"/auth/session", %{"email" => email, "password" => password})

    assert redirected_to(conn) == ~p"/dashboard"
    assert get_session(conn, :user_token)

    recycle(conn)
  end

  # The topic the browser's live socket joins, as sign-in stored it.
  defp live_socket_topic(browser) do
    browser = get(browser, ~p"/dashboard")
    assert topic = get_session(browser, :live_socket_id)
    topic
  end

  defp assert_signed_out(browser) do
    assert redirected_to(get(browser, ~p"/dashboard")) =~ ~r{^/auth/login}
    assert {:error, {:redirect, %{to: "/auth/login" <> _query}}} = live(browser, ~p"/dashboard")
  end
end
