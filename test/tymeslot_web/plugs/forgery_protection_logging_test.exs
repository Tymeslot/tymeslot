defmodule TymeslotWeb.Plugs.ForgeryProtectionLoggingTest do
  # The refusal is logged at :info, below the level the test environment logs.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :plugs
  @moduletag :security
  @moduletag sync: :logger

  alias Tymeslot.Test.LogCapture

  # The request is refused before the token is looked up, so on a real one the
  # token in the path still works.
  for {path, masked} <- [
        {"/auth/invitation/3f9c1b7e5a2d4c6f8e0b1a3c5d7f9e2b", "/auth/invitation/:id"},
        {"/seat/3f9c1b7e5a2d4c6f8e0b1a3c5d7f9e2b/cancel", "/seat/:id/cancel"}
      ] do
    test "a refused request's log line hides the token in #{masked}", %{conn: conn} do
      event =
        LogCapture.with_capture([logger_level: :info, scope: :test], fn ->
          conn
          |> put_private(:plug_skip_csrf_protection, false)
          |> post(unquote(path), %{"_csrf_token" => "stale-token"})

          LogCapture.await_log("stale or missing CSRF token")
        end)

      assert event.meta.path == unquote(masked)
    end
  end
end
