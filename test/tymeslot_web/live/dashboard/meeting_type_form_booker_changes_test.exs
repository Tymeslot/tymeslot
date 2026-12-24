defmodule TymeslotWeb.Dashboard.MeetingTypeFormBookerChangesTest do
  @moduledoc """
  The toggle that lets invitees cancel and reschedule on their own. It is on
  for every type until the host turns it off, and a group type shows it only
  while it is off, as its participants manage their own spots.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingTypes

  setup :setup_dashboard_user

  @toggle "[data-testid='allow-booker-changes-toggle']"

  defp open_form(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

  defp saved(meeting_type),
    do: MeetingTypes.get_meeting_type(meeting_type.id, meeting_type.user_id)

  test "turning it off and on again autosaves it", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user)
    view = open_form(conn, meeting_type)

    assert has_element?(view, "#meeting-type-form-tabs-panel-booking #{@toggle}[checked]")

    view |> element(@toggle) |> render_click()
    assert saved(meeting_type).allow_booker_changes == false

    view |> element(@toggle) |> render_click()
    assert saved(meeting_type).allow_booker_changes == true
  end

  test "a type with changes off opens with the toggle off", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user, allow_booker_changes: false)
    view = open_form(conn, meeting_type)

    assert has_element?(view, @toggle)
    refute has_element?(view, "#{@toggle}[checked]")
  end

  test "a type offering a series says that series bookings keep their links", ctx do
    note = "[data-testid='booker-changes-series-note']"

    series =
      insert(:meeting_type,
        user: ctx.user,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 12
      )

    view = open_form(ctx.conn, series)
    refute has_element?(view, note)

    view |> element(@toggle) |> render_click()
    assert has_element?(view, note, "Invitees who book a series can still cancel")

    single = insert(:meeting_type, user: ctx.user, allow_booker_changes: false)
    refute ctx.conn |> open_form(single) |> has_element?(note)

    package =
      insert(:meeting_type,
        user: ctx.user,
        max_participants: 10,
        fixed_dates: true,
        series_mode: :package,
        allow_booker_changes: false
      )

    view = open_form(ctx.conn, package)
    assert has_element?(view, @toggle)
    refute has_element?(view, note)
  end

  test "a group type does not show it", %{conn: conn, user: user} do
    view = open_form(conn, insert(:meeting_type, user: user, max_participants: 10))

    refute has_element?(view, @toggle)
  end

  # It still applies to the one-to-one bookings made before the type became a
  # group type.
  test "a group type with changes off can turn them back on", %{conn: conn, user: user} do
    meeting_type =
      insert(:meeting_type,
        user: user,
        max_participants: 10,
        allow_booker_changes: false,
        locations: [in_person_location([insert(:venue, user: user)])]
      )

    view = open_form(conn, meeting_type)
    assert has_element?(view, "#{@toggle}:not([checked])")

    view |> element(@toggle) |> render_click()

    assert saved(meeting_type).allow_booker_changes == true
    # Kept in place, so a slip can be undone.
    assert has_element?(view, "#{@toggle}[checked]")
    refute conn |> open_form(saved(meeting_type)) |> has_element?(@toggle)
  end
end
