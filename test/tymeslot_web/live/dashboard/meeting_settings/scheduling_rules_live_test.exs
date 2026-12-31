defmodule TymeslotWeb.Dashboard.MeetingSettings.SchedulingRulesLiveTest do
  @moduledoc """
  The scheduling rules section of the meeting type editor: a meeting type
  overrides its schedule's buffers, notice and booking window, and an empty
  field hands the rule back to the schedule.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :availability
  @moduletag :live

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Availability.Schedules
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles

  setup :setup_dashboard_user

  setup %{user: user} do
    profile = Profiles.get_profile(user.id)

    default =
      case Schedules.get_default(profile.id) do
        nil ->
          {:ok, schedule} = Schedules.create_default(profile.id)
          schedule

        schedule ->
          schedule
      end

    {:ok, default} = Schedules.update_policy(default, %{buffer_before_minutes: 20})
    {:ok, evenings} = Schedules.create(profile.id, %{name: "Evenings"})
    {:ok, evenings} = Schedules.update_policy(evenings, %{buffer_before_minutes: 35})

    meeting_type = insert(:meeting_type, user: user, availability_schedule_id: nil)

    %{default: default, evenings: evenings, meeting_type: meeting_type}
  end

  @before "#meeting-type-scheduling-rules-buffer_before_minutes"

  defp open_editor(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

  defp change_rule(view, field, value) do
    view
    |> element("#meeting-type-scheduling-rules-#{field}")
    |> render_change(%{"meeting_type" => %{field => value}})
  end

  test "each field names the value it inherits from the picked schedule", %{
    conn: conn,
    evenings: evenings,
    meeting_type: meeting_type
  } do
    view = open_editor(conn, meeting_type)

    assert has_element?(view, "#{@before}-hint", "Schedule: 20")

    view
    |> element("[phx-click='update_availability_schedule'][phx-value-schedule='#{evenings.id}']")
    |> render_click()

    assert has_element?(view, "#{@before}-hint", "Schedule: 35")
  end

  test "warns when the type's own notice outlasts the window its schedule sets", %{
    conn: conn,
    default: default,
    meeting_type: meeting_type
  } do
    {:ok, _default} = Schedules.update_policy(default, %{advance_booking_days: 14})
    view = open_editor(conn, meeting_type)

    refute has_element?(view, "[data-testid='closed-window-warning']")

    change_rule(view, "min_advance_hours", "336")
    assert has_element?(view, "[data-testid='closed-window-warning']")

    change_rule(view, "advance_booking_days", "60")
    refute has_element?(view, "[data-testid='closed-window-warning']")
  end

  # The type stores a 60-day window and two weeks' notice; its schedule's window
  # is 14 days, which that notice would close.
  for {field, refused} <- [
        {"advance_booking_days", "2.5"},
        {"advance_booking_days", "0"},
        {"min_advance_hours", "9999"}
      ] do
    test "warns by the stored rule while #{field} holds the refused #{refused}", %{
      conn: conn,
      user: user,
      default: default
    } do
      {:ok, _default} = Schedules.update_policy(default, %{advance_booking_days: 14})

      meeting_type =
        insert(:meeting_type, user: user, advance_booking_days: 60, min_advance_hours: 336)

      view = open_editor(conn, meeting_type)
      change_rule(view, unquote(field), unquote(refused))

      assert has_element?(view, "#meeting-type-scheduling-rules-#{unquote(field)}-error")
      refute has_element?(view, "[data-testid='closed-window-warning']")

      # Clearing the window hands it back to the schedule, which closes it.
      change_rule(view, "min_advance_hours", "336")
      change_rule(view, "advance_booking_days", "")
      assert has_element?(view, "[data-testid='closed-window-warning']")
    end
  end

  test "a refused rule marks the Booking Rules tab until it is corrected", %{
    conn: conn,
    meeting_type: meeting_type
  } do
    view = open_editor(conn, meeting_type)
    tab = "#meeting-type-form-tabs-tab-booking"

    assert has_element?(view, tab)
    refute has_element?(view, tab, "This tab contains errors")

    change_rule(view, "min_advance_hours", "2.5")
    assert has_element?(view, tab, "This tab contains errors")

    change_rule(view, "min_advance_hours", "2")
    refute has_element?(view, tab, "This tab contains errors")
  end

  test "a value typed in is saved as this meeting type's own rule", %{
    conn: conn,
    user: user,
    meeting_type: meeting_type
  } do
    view = open_editor(conn, meeting_type)

    change_rule(view, "buffer_before_minutes", "0")

    saved = MeetingTypes.get_meeting_type(meeting_type.id, user.id)
    assert saved.buffer_before_minutes == 0
    assert saved.min_advance_hours == nil
    assert has_element?(view, ~s|#{@before}[value="0"]|)
  end

  test "clearing a field hands the rule back to the schedule", %{
    conn: conn,
    user: user
  } do
    meeting_type = insert(:meeting_type, user: user, min_advance_hours: 48)
    view = open_editor(conn, meeting_type)

    assert has_element?(view, ~s|#meeting-type-scheduling-rules-min_advance_hours[value="48"]|)

    change_rule(view, "min_advance_hours", "")

    assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).min_advance_hours == nil
  end

  test "a value out of range is refused and left in the input with an error", %{
    conn: conn,
    user: user,
    meeting_type: meeting_type
  } do
    view = open_editor(conn, meeting_type)

    html = change_rule(view, "buffer_after_minutes", "500")

    assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).buffer_after_minutes == nil

    assert has_element?(
             view,
             ~s|#meeting-type-scheduling-rules-buffer_after_minutes[value="500"]|
           )

    assert html =~ "must be less than or equal to 120"
  end

  test "a value that is not a whole number is refused, and the stored rule kept", %{
    conn: conn,
    user: user
  } do
    meeting_type = insert(:meeting_type, user: user, min_advance_hours: 48)
    view = open_editor(conn, meeting_type)
    notice = "#meeting-type-scheduling-rules-min_advance_hours"

    change_rule(view, "min_advance_hours", "2.5")

    assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).min_advance_hours == 48
    assert has_element?(view, ~s|#{notice}[value="2.5"]|)
    assert has_element?(view, "#{notice}-error", "must be a whole number")
    assert render(view) =~ "Unsaved changes"

    # The refused rule stays marked while another one is saved.
    change_rule(view, "buffer_before_minutes", "10")

    saved = MeetingTypes.get_meeting_type(meeting_type.id, user.id)
    assert {saved.buffer_before_minutes, saved.min_advance_hours} == {10, 48}
    assert has_element?(view, "#{notice}-error", "must be a whole number")
    assert render(view) =~ "Unsaved changes"

    change_rule(view, "min_advance_hours", "")

    assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).min_advance_hours == nil
    refute has_element?(view, "#{notice}-error")
    assert render(view) =~ "All changes saved"
  end

  for field <-
        ~w(buffer_before_minutes buffer_after_minutes min_advance_hours advance_booking_days) do
    test "ties a refused #{field} to its input for screen readers, beside its hint", %{
      conn: conn,
      meeting_type: meeting_type
    } do
      view = open_editor(conn, meeting_type)
      id = "meeting-type-scheduling-rules-#{unquote(field)}"

      refute has_element?(view, "##{id}[aria-invalid]")

      change_rule(view, unquote(field), "99999")

      assert has_element?(
               view,
               "##{id}[aria-invalid='true'][aria-describedby='#{id}-error #{id}-hint']"
             )

      assert has_element?(view, "##{id}-error", "must be less than or equal to")
      assert has_element?(view, "##{id}-hint")
    end
  end
end
