defmodule TymeslotWeb.E2E.EventFloodTest do
  @moduledoc """
  A page that floods its socket is cut off, and comes back by itself.

  The events go to a LiveComponent, which a hook on the LiveView would never
  see, over a real WebSocket. Only a browser has the client that reconnects.
  """
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :security
  @moduletag sync: :browser

  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestHelpers.Eventually

  test "flooding a component's events closes the socket once, and the page reconnects",
       %{conn: conn} do
    {conn, _user} = log_in_via_browser(conn, %{dashboard_tour_seen_at: DateTime.utc_now(:second)})

    conn =
      conn
      |> visit("/dashboard/calendar")
      |> wait_for_dashboard()

    LogCapture.attach(level: :warning)

    assert evaluate_script(conn, """
             const component = document.querySelector("[phx-hook='CalendarCanvas']")
               .closest("[data-phx-component]");
             window.socketCloses = 0;
             window.liveSocket.socket.onClose(() => window.socketCloses++);
             const { channel } = window.liveSocket.main;
             for (let i = 0; i < 1600; i++) {
               channel.push("event", {
                 type: "hook",
                 event: "calendar:toggle_menu",
                 value: { menu: "shortcuts" },
                 cid: Number(component.dataset.phxComponent),
               });
             }
             return true;
           """)

    assert_receive {:captured_log, %{meta: %{event_type: "liveview_event_flood"}}}, 10_000

    Eventually.eventually(
      fn ->
        evaluate_script(conn, "return window.socketCloses") == 1 and
          evaluate_script(conn, "return window.liveSocket.isConnected()")
      end,
      timeout: 10_000
    )

    wait_for_dashboard(conn)
    refute_received {:captured_log, %{meta: %{event_type: "liveview_event_flood"}}}
  end
end
