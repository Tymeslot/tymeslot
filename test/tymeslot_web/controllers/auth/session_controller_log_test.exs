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
