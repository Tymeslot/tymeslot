defmodule TymeslotWeb.AuthLiveSignupHeadlessTest do
  @moduledoc """
  A sign-up from a browser that declares itself headless, through the real form:
  the screen it is shown is a new account's, whether or not one was created.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :auth
  @moduletag :security

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Repo

  @headless "Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/159.0.0.0 Safari/537.36"
  @chrome "Mozilla/5.0 (X11; Linux x86_64) Chrome/159.0.0.0 Safari/537.36"

  setup do
    %{email: "headless-#{System.unique_integer([:positive])}@example.com"}
  end

  test "is shown success but gets no account when the check is on", %{conn: conn, email: email} do
    with_scoped_config(:tymeslot, :refuse_headless_signups, true)

    assert sign_up(conn, @headless, email) =~ "Account created successfully"
    refute Repo.get_by(UserSchema, email: email)
  end

  test "gets an account when the check is off", %{conn: conn, email: email} do
    with_scoped_config(:tymeslot, :refuse_headless_signups, false)

    assert sign_up(conn, @headless, email) =~ "Account created successfully"
    assert Repo.get_by(UserSchema, email: email)
  end

  test "leaves an ordinary browser's sign-up alone when the check is on",
       %{conn: conn, email: email} do
    with_scoped_config(:tymeslot, :refuse_headless_signups, true)

    assert sign_up(conn, @chrome, email) =~ "Account created successfully"
    assert Repo.get_by(UserSchema, email: email)
  end

  defp sign_up(conn, user_agent, email) do
    {:ok, view, _html} =
      conn |> put_req_header("user-agent", user_agent) |> live(~p"/auth/signup")

    view
    |> form("#signup-form", %{"user" => %{"email" => email, "password" => "ValidPassword123!"}})
    |> render_submit()

    assert_patch(view, ~p"/auth/verify-email?signed_up=1")
    render(view)
  end
end
