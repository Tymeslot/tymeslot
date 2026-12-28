defmodule TymeslotWeb.Dashboard.TimezoneOtherTabsTest do
  @moduledoc """
  A time zone changed in one dashboard tab reaches the host's other open
  tabs: the calendar and the agenda show their times in the new zone without
  a reload, while a form open there keeps both the times typed in it and
  their meaning.

  The calendar's clock is frozen at 08:00 UTC on Wednesday 14 October 2026,
  and the host moves from London (UTC+1 that day) to New York (UTC-4).
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :live

  import Tymeslot.Factory, only: [insert: 2]
  import TymeslotWeb.CalendarSurfaceHelpers

  @task_timeout 5_000

  setup %{conn: conn}, do: owner(conn)

  # Changes the zone on the settings page, as the host does in another tab.
  defp move_to_new_york(conn) do
    {:ok, settings, _html} = live(conn, ~p"/dashboard/settings")

    settings
    |> element("#timezone-form-container button[phx-click='toggle_timezone_dropdown']")
    |> render_click()

    settings |> element("#timezone-search") |> render_keyup(%{value: "New York"})
    settings |> element("[phx-click='change_timezone']", "New York") |> render_click()
    assert render(settings) =~ "Timezone updated to"
  end

  defp clock(datetime, zone),
    do: datetime |> DateTime.shift_zone!(zone) |> Calendar.strftime("%H:%M")

  defp poll_meeting(user) do
    insert(:meeting,
      organizer_user: user,
      managed_by_host: true,
      status: "confirmed",
      start_time: ~U[2026-10-15 13:00:00Z],
      end_time: ~U[2026-10-15 13:30:00Z]
    )
  end

  test "the calendar draws its events and names its zone anew", %{
    conn: conn,
    integration: integration
  } do
    standup = event(integration, "work", "Team Standup", ~U[2026-10-14 13:00:00Z])
    id = "event-#{standup.id}"
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    assert has_element?(lv, "#calendar-rail-timezone", "London")

    move_to_new_york(conn)
    render(lv)

    assert_push_event(lv, "calendar:events", %{reset: true, events: events, now: now})
    assert %{start: "2026-10-14T09:00"} = Enum.find(events, &(&1.id == id))
    assert now == "2026-10-14T04:00"
    assert has_element?(lv, "#calendar-rail-timezone", "New York")
  end

  # The agenda reads the real clock, so its meeting is set by it.
  test "the overview's agenda shows its times anew", %{conn: conn, user: user} do
    starts_at = DateTime.utc_now() |> DateTime.add(2, :hour) |> DateTime.truncate(:second)

    insert(:meeting,
      organizer_user: user,
      organizer_email: user.email,
      title: "Quarterly review",
      status: "confirmed",
      start_time: starts_at,
      end_time: DateTime.add(starts_at, 1, :hour)
    )

    in_london = clock(starts_at, "Europe/London")
    in_new_york = clock(starts_at, "America/New_York")

    {:ok, lv, _html} = live(conn, ~p"/dashboard/overview")
    assert has_element?(lv, "main", in_london)

    move_to_new_york(conn)

    assert has_element?(lv, "main", in_new_york)
    refute has_element?(lv, "main", in_london)
  end

  test "the pages with a LiveView of their own take it without a clause for it", %{conn: conn} do
    {:ok, analytics, _html} = live(conn, ~p"/dashboard/analytics")
    {:ok, account, _html} = live(conn, ~p"/dashboard/account")

    move_to_new_york(conn)

    assert has_element?(analytics, "h1", "Analytics")
    assert has_element?(account, "h1", "Account")
  end

  test "a New event form keeps its times as typed, and says which zone they are in", %{
    conn: conn,
    integration: integration
  } do
    test_pid = self()
    forward_creates(test_pid)
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open_panel_draft(lv, integration)

    render_change(new_event_form(lv), %{
      "_target" => ["title"],
      "title" => "Lunch with Grace"
    })

    refute has_element?(lv, "#calendar-panel-new-timezone")

    move_to_new_york(conn)

    assert has_element?(lv, "#calendar-panel-new-title[value='Lunch with Grace']")
    assert has_element?(lv, "#calendar-panel-new-form [name=start][value='2026-10-15T13:00']")
    assert has_element?(lv, "#calendar-panel-new-timezone", "London")

    # The form's 13:00 is London's; the grid around it is New York's.
    render(lv)
    assert %{start: "2026-10-15T08:00"} = Enum.find(last_events(lv), &(&1.id == "draft-d1"))

    lv |> new_event_form() |> render_submit(%{"intent" => "create"})
    assert_receive {:provider_call, _task, payload}, @task_timeout
    assert DateTime.compare(payload.start_time, ~U[2026-10-15 12:00:00Z]) == :eq
  end

  test "a new form opened after the change is in the new zone", %{
    conn: conn,
    integration: integration
  } do
    forward_creates(self())
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    move_to_new_york(conn)

    open_panel_draft(lv, integration)
    refute has_element?(lv, "#calendar-panel-new-timezone")

    lv |> new_event_form() |> render_submit(%{"intent" => "create"})
    assert_receive {:provider_call, _task, payload}, @task_timeout
    assert DateTime.compare(payload.start_time, ~U[2026-10-15 17:00:00Z]) == :eq
  end

  test "the dialog moving a meeting keeps the zone its new time is typed in", %{
    conn: conn,
    user: user
  } do
    meeting = poll_meeting(user)
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    canvas_push(lv, "calendar:open", %{"id" => "booking-#{meeting.id}"})
    lv |> element("#calendar-preview-reschedule") |> render_click()
    assert has_element?(lv, "[data-testid='host-move-form']", "London")

    move_to_new_york(conn)

    assert has_element?(lv, "[data-testid='host-move-form']", "London")
  end

  # The events of the last `calendar:events` push the LiveView has made.
  defp last_events(lv, events \\ nil) do
    %{proxy: {ref, _topic, _pid}} = lv

    receive do
      {^ref, {:push_event, "calendar:events", %{events: events}}} -> last_events(lv, events)
    after
      0 -> events
    end
  end
end
