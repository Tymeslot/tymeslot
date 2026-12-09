defmodule TymeslotWeb.E2E.TooltipTest do
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :profiles
  @moduletag sync: :browser

  @tip "#language-automatic-tip"

  test "a tooltip shows on hover and on keyboard focus, and Escape dismisses it", %{conn: conn} do
    {conn, _user} = log_in_via_browser(conn)
    conn = conn |> visit("/dashboard/account") |> wait_for_live()

    # Hover shows it, and it is a real popover carrying the text.
    conn
    |> mouse_move("button[aria-describedby='language-automatic-tip']")
    |> assert_has("#{@tip}:popover-open", text: "Follow your browser's language setting")
    |> assert_placed_on_screen()

    # Tabbing to the control shows it; Escape closes it while focus stays.
    conn
    |> mouse_move("h1")
    |> refute_has("#{@tip}:popover-open")
    |> tab_to("language-automatic-tip")
    |> assert_has("#{@tip}:popover-open")
    |> press_key("Escape")
    |> refute_has("#{@tip}:popover-open")
  end

  # The bubble was placed by the script, inside the viewport and not at the
  # popover's default centre of the screen.
  defp assert_placed_on_screen(conn) do
    rect =
      evaluate_script(conn, """
      const tip = document.querySelector("#{@tip}");
      const b = tip.getBoundingClientRect();
      return {top: b.top, left: b.left, right: b.right, vw: innerWidth, style: tip.style.top};
      """)

    assert rect["style"] != ""
    assert rect["top"] >= 0
    assert rect["left"] >= 0
    assert rect["right"] <= rect["vw"]

    conn
  end

  # Presses Tab from the top of the page until the focused control is the one
  # describing `tip_id`.
  defp tab_to(conn, tip_id, tries \\ 40) do
    evaluate_script(conn, "document.activeElement && document.activeElement.blur()")
    tab_until_described_by(conn, tip_id, tries)
  end

  defp tab_until_described_by(_conn, tip_id, 0),
    do: flunk("Tab never reached the control for #{tip_id}")

  defp tab_until_described_by(conn, tip_id, tries) do
    conn = press_key(conn, "Tab")

    if evaluate_script(conn, "return document.activeElement.getAttribute('aria-describedby')") ==
         tip_id,
       do: conn,
       else: tab_until_described_by(conn, tip_id, tries - 1)
  end
end
