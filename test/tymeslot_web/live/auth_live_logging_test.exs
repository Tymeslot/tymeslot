defmodule TymeslotWeb.AuthLiveLoggingTest do
  # Lowers the global Logger level to read the page's debug lines, which the
  # LiveView process writes.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :auth
  @moduletag sync: :logger

  alias Tymeslot.Test.LogCapture

  test "rendering and moving between auth screens is logged at debug only", %{conn: conn} do
    LogCapture.attach(logger_level: :debug, scope: :test)

    {:ok, view, _html} = live(conn, ~p"/auth/login")
    render_click(view, "navigate_to", %{"to" => "reset_password"})

    lines =
      for %{level: level, msg: msg} <- LogCapture.drain(),
          text = LogCapture.message_text(msg),
          String.starts_with?(text, "AuthLive: "),
          do: {level, text}

    assert lines |> Enum.uniq() |> Enum.sort() == [
             {:debug, "AuthLive: handle_params completed"},
             {:debug, "AuthLive: navigate_to event received"},
             {:debug, "AuthLive: navigating"}
           ]
  end
end
