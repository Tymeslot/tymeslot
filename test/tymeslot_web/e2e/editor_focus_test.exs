defmodule TymeslotWeb.E2E.EditorFocusTest do
  @moduledoc """
  A dashboard editor opened and closed by keyboard alone: the focus goes to the
  editor's heading and back to the button that opened it, rather than to the
  top of the document. Only a browser drops the focus with the button that
  held it, and only its order of applying a patch and an event decides whether
  the heading is there to take it.
  """
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :dashboard
  @moduletag sync: :browser

  test "a meeting type's editor", %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)
    type = insert(:meeting_type, user: user, name: "Discovery Call")
    opener = "meeting-type-card-edit-#{type.id}"

    conn = conn |> visit("/dashboard/meeting-settings") |> wait_for_live()

    conn
    |> press_enter_on("##{opener}")
    |> assert_has("#meeting-type-editor-title:focus", text: "Edit Meeting Type")
    # The next stop is the editor's own first control, not the page's.
    |> press_key("Tab")
    |> assert_has("button[phx-click='close_edit_overlay']:focus")
    |> press_key("Enter")
    |> assert_has("##{opener}:focus")
  end

  test "the theme customiser, which has an address of its own", %{conn: conn} do
    {conn, _user} = log_in_via_browser(conn)

    conn
    |> visit("/dashboard/pages")
    |> wait_for_live()
    |> press_enter_on("#customise-theme-1")
    |> assert_has("#theme-customisation-title:focus")
    |> press_enter_on("button[phx-click='close_customization']")
    |> assert_has("#customise-theme-1:focus")
    |> visit("/dashboard/pages/customize/1")
    |> wait_for_live()
    |> assert_has("#theme-customisation-title")
    |> refute_has("#theme-customisation-title:focus")
  end

  defp press_enter_on(conn, selector) do
    conn
    |> assert_has(selector)
    |> execute_script(~s|document.querySelector("#{selector}").focus();|)
    |> press_key("Enter")
  end
end
