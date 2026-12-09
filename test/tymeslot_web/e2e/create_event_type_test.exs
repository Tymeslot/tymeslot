defmodule TymeslotWeb.E2E.CreateEventTypeTest do
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :meeting_types
  @moduletag sync: :browser

  test "user can create a meeting type from the dashboard", %{conn: conn} do
    {conn, _user} = log_in_via_browser(conn)

    conn =
      conn
      |> visit("/dashboard/meeting-settings")
      |> wait_for_live()
      |> click("button", "Add Meeting Type")
      |> fill_field("input[name='meeting_type[name]']", "Quick Chat")
      |> fill_field("input[name='meeting_type[duration]']", "30")
      |> click("button[type='submit']", "Create meeting type")
      # Creating switches the same form to editing the new type.
      |> assert_has("[aria-live='polite']", text: "All changes saved")
      |> click("button", "Done")

    # Should see the new type in the list (name is in an h2)
    conn = assert_has(conn, "h2", text: "Quick Chat")

    # The populated list at the narrowest supported viewport. Asserting on the
    # row keeps this honest: an empty list would fit trivially.
    conn
    |> resize_to_mobile()
    |> visit("/dashboard/meeting-settings")
    |> wait_for_live()
    |> assert_has("h2", text: "Quick Chat")
    |> assert_no_horizontal_overflow("meeting settings at 320px")
  end
end
