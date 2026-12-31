defmodule TymeslotWeb.Dashboard.MeetingTypeFormShowAsFreeTest do
  @moduledoc """
  The toggle that marks a meeting type's bookings as free time on the host's
  calendar auto-saves, and the form opens showing what is stored.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingTypes

  setup :setup_dashboard_user

  @toggle "#show-as-free-toggle"

  defp open_form(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

  defp stored(meeting_type),
    do: MeetingTypes.get_meeting_type(meeting_type.id, meeting_type.user_id).show_as_free

  test "turning it on and off again autosaves it", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user)
    view = open_form(conn, meeting_type)
    refute has_element?(view, "#{@toggle}[checked]")

    view |> element(@toggle) |> render_click()
    assert stored(meeting_type)
    assert conn |> open_form(meeting_type) |> has_element?("#{@toggle}[checked]")

    view |> element(@toggle) |> render_click()
    refute stored(meeting_type)
  end
end
