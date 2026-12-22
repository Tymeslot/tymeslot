defmodule TymeslotWeb.SessionControllerLogTest do
  @moduledoc """
  What the sign-in and verification endpoints write to the log for a request
  they turn away.
  """

  # async: false - lowers the primary Logger level to see info lines.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :auth
  @moduletag sync: :logger

  alias Phoenix.Flash
  alias Tymeslot.Auth.Verification
  alias Tymeslot.Factory
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Plugs.SignupBrowser

  describe "POST /auth/session with input the form check rejects" do
    test "logs one event naming the fields and the client, never the values", %{conn: conn} do
      conn = put_req_header(conn, "user-agent", "login-client/1.0")

      {_conn, events} =
        capture(fn ->
          post(conn, ~p"/auth/session", %{"email" => "someone@example.com", "password" => ""})
        end)

      assert [%{level: :info, meta: meta} = event] = matching(events, ~r/^Security event$/)

      assert %{
               event_type: "login_input_rejected",
               reason: "password",
               ip_address: "127.0.0.0/24",
               user_agent: "login-client/1.0"
             } = meta

      refute LogCapture.dump(event) =~ "someone"
    end

    test "names both fields of a blank form", %{conn: conn} do
      {_conn, events} =
        capture(fn -> post(conn, ~p"/auth/session", %{"email" => "", "password" => ""}) end)

      assert [%{meta: %{event_type: "login_input_rejected", reason: "email,password"}}] =
               matching(events, ~r/^Security event$/)
    end
  end

  describe "POST /auth/verify-complete/:token with a spent link" do
    test "logs one line at info, and says the link is no longer valid", %{conn: conn} do
      conn = get(conn, ~p"/auth/signup")
      user = Factory.insert(:user, verified_at: nil)

      {:ok, _user, token} =
        Verification.issue_verification_token(user.id, SignupBrowser.id(conn))

      post(recycle(conn), ~p"/auth/verify-complete/#{token}")

      {second, events} =
        capture(fn -> post(recycle(conn), ~p"/auth/verify-complete/#{token}") end)

      assert Flash.get(second.assigns.flash, :error) =~ "no longer valid"

      assert [%{level: :info, meta: %{reason: ":invalid_token"}}] =
               matching(events, ~r/verification|Account operation failed/i)

      assert Enum.reject(events, &(&1.level in [:debug, :info])) == []
    end
  end

  defp capture(request) do
    result = LogCapture.with_capture([logger_level: :info, scope: :test], request)
    {result, LogCapture.drain()}
  end

  defp matching(events, pattern),
    do: Enum.filter(events, &(LogCapture.message_text(&1.msg) =~ pattern))
end
