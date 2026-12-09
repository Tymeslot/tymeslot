defmodule TymeslotWeb.E2E.FlashFocusTest do
  @moduledoc """
  On a phone the flash group sits fixed at the bottom of the screen, over
  whatever field is there. After a save, a toast lying over the field the
  user moves to steps aside (the `Flash` hook's `.flash-yield`) until the
  focus leaves that field, so the field can be seen and tapped. Only a
  browser lays the toast over the field, which is why this lives here.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.TestHelpers.Eventually

  @moduletag :e2e
  @moduletag :notifications
  @moduletag sync: :browser

  @toast "#app-flash-group-info"

  test "a toast over the focused field steps aside, and returns once the focus leaves",
       %{conn: conn} do
    {conn, _user} = log_in_via_browser(conn, %{dashboard_tour_seen_at: DateTime.utc_now(:second)})

    conn =
      conn
      |> resize_window(390, 844)
      |> visit("/dashboard/settings")
      |> wait_for_dashboard()
      |> click("#profile-time-format-toggle button[value='24h']")
      |> assert_has(@toast, text: "Time format updated")

    # The page's last text field, brought to the bottom of the screen, where
    # the toast is. The overlap is checked first, so the test cannot pass on a
    # layout where the two never met.
    assert evaluate_script(conn, """
             const fields = document.querySelectorAll("#dashboard-root input[type='text']");
             const field = fields[fields.length - 1];
             field.id ||= "flash-focus-field";
             field.scrollIntoView({ block: "end" });
             const a = field.getBoundingClientRect();
             const b = document.querySelector("#{@toast}").getBoundingClientRect();
             return a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
           """)

    execute_script(conn, """
    const fields = document.querySelectorAll("#dashboard-root input[type='text']");
    fields[fields.length - 1].focus();
    """)

    Eventually.eventually(fn -> toast_opacity(conn) == "0" end, timeout: 2000)

    assert evaluate_script(conn, """
             const fields = document.querySelectorAll("#dashboard-root input[type='text']");
             const field = fields[fields.length - 1];
             const r = field.getBoundingClientRect();
             const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
             return hit !== null && !hit.closest("#app-flash-group");
           """)

    execute_script(conn, "document.activeElement.blur();")

    Eventually.eventually(fn -> toast_opacity(conn) == "1" end, timeout: 2000)
  end

  defp toast_opacity(conn) do
    evaluate_script(conn, """
    const toast = document.querySelector("#{@toast}");
    return toast ? getComputedStyle(toast).opacity : null;
    """)
  end
end
