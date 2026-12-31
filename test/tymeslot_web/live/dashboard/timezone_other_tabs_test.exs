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

  alias Ecto.Changeset
  alias Tymeslot.Analytics.EventQueries
  alias Tymeslot.Availability.AvailabilityOverrideQueries
  alias Tymeslot.Invitations
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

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

  test "a page with a LiveView of its own takes it without a clause for it", %{conn: conn} do
    {:ok, account, _html} = live(conn, ~p"/dashboard/account")

    move_to_new_york(conn)

    assert has_element?(account, "h1", "Account")
  end

  test "Analytics counts its visits by the new zone's days", %{conn: conn, user: user} do
    # Half past one at night in London, the evening before in New York.

    {:ok, visit} =
      EventQueries.insert(%{
        event_type: "booking_page_view",
        path: "/u/#{user.id}",
        user_id: user.id,
        visitor_hash: "hash-a",
        tracking_params: %{}
      })

    visit
    |> Changeset.change(inserted_at: ~U[2026-10-11 00:30:00.000000Z])
    |> Repo.update!()

    {:ok, lv, _html} = live(conn, ~p"/dashboard/analytics")
    assert has_element?(lv, "#visits-readout-2026-10-11[aria-label='2026-10-11: 1 visit']")

    move_to_new_york(conn)

    assert has_element?(lv, "#visits-readout-2026-10-10[aria-label='2026-10-10: 1 visit']")
  end

  test "an invitation made in meeting settings expires at the end of the new zone's day", %{
    conn: conn,
    user: user
  } do
    type = insert(:meeting_type, user: user, invitation_only: true)
    {:ok, lv, _html} = live(conn, ~p"/dashboard/meeting-settings")
    lv |> element("[phx-click='edit_type'][phx-value-id='#{type.id}']") |> render_click()

    move_to_new_york(conn)
    render(lv)

    lv
    |> form("#invitations-#{type.id}-form", %{})
    |> render_submit(invitation: %{expires_on: "2030-06-15"})

    # 23:59:59 on 15 June in New York (UTC-4).
    assert [%{invitation: %{expires_at: ~U[2030-06-16 03:59:59Z]}}] =
             Invitations.list(user.id, type)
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

  # Quick create lives in the browser, so its draft outlasts the change there
  # and arrives afterwards with the zone it was started in.
  describe "a quick-create draft started before the change" do
    test "is saved at the time it was given", %{conn: conn, integration: integration} do
      forward_creates(self())
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      move_to_new_york(conn)

      canvas_push(
        lv,
        "calendar:create",
        panel_draft(integration, %{"timezone" => "Europe/London"})
      )

      assert_reply(lv, %{accepted: true})
      assert_receive {:provider_call, _task, payload}, @task_timeout
      assert DateTime.compare(payload.start_time, ~U[2026-10-15 12:00:00Z]) == :eq
    end

    test "opens in the panel in its own zone, and says so", %{
      conn: conn,
      integration: integration
    } do
      forward_creates(self())
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      move_to_new_york(conn)

      open_panel_draft(lv, integration, %{"timezone" => "Europe/London"})
      assert has_element?(lv, "#calendar-panel-new-timezone", "London")

      lv |> new_event_form() |> render_submit(%{"intent" => "create"})
      assert_receive {:provider_call, _task, payload}, @task_timeout
      assert DateTime.compare(payload.start_time, ~U[2026-10-15 12:00:00Z]) == :eq
    end

    test "is read in the calendar's zone when it names none that exists", %{
      conn: conn,
      integration: integration
    } do
      forward_creates(self())
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")

      canvas_push(lv, "calendar:create", panel_draft(integration, %{"timezone" => "Mars/Base"}))

      assert_receive {:provider_call, _task, payload}, @task_timeout
      assert DateTime.compare(payload.start_time, ~U[2026-10-15 12:00:00Z]) == :eq
    end

    test "opens its hours for booking at the instant it was given", %{conn: conn, user: user} do
      profile = Repo.get_by!(ProfileSchema, user_id: user.id)
      schedule = insert(:availability_schedule, profile: profile, is_default: true)
      type = insert(:meeting_type, user: user, name: "Intro call", duration_minutes: 30)
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      move_to_new_york(conn)

      canvas_push(lv, "calendar:open_booking", %{
        "draft" => "d1",
        "meeting_type" => type.id,
        "start" => "2026-10-19T17:00",
        "end" => "2026-10-19T18:30",
        "repeat" => "once",
        "timezone" => "Europe/London"
      })

      assert_reply(lv, %{accepted: true})

      # The hours are kept in the host's zone, New York by now.
      assert %{start_time: ~T[12:00:00], end_time: ~T[13:30:00]} =
               AvailabilityOverrideQueries.get_override_by_schedule_and_date(
                 schedule.id,
                 ~D[2026-10-19]
               )

      assert has_element?(lv, "#calendar-toast", "12:00 to 13:30")
    end
  end

  # The grid keeps its old times until the new ones reach the browser.
  describe "a time read off the grid before the change" do
    test "is blocked at the hours it was labelled with", %{conn: conn, integration: integration} do
      forward_creates(self())
      assert integration.id
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      move_to_new_york(conn)

      canvas_push(lv, "calendar:block", %{
        "start" => "2026-10-15T14:00",
        "end" => "2026-10-15T17:00",
        "timezone" => "Europe/London"
      })

      assert_reply(lv, %{accepted: true})
      assert_receive {:provider_call, _task, payload}, @task_timeout
      assert DateTime.compare(payload.start_time, ~U[2026-10-15 13:00:00Z]) == :eq
      assert DateTime.compare(payload.end_time, ~U[2026-10-15 16:00:00Z]) == :eq
    end

    test "is where a dragged event goes", %{conn: conn, integration: integration} do
      standup = event(integration, "work", "Team Standup", ~U[2026-10-14 13:00:00Z])
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      move_to_new_york(conn)
      render(lv)

      canvas_push(lv, "calendar:move", %{
        "id" => "event-#{standup.id}",
        "start" => "2026-10-14T15:00",
        "end" => "2026-10-14T16:00",
        "timezone" => "Europe/London"
      })

      # 15:00 in London is 10:00 in New York.
      assert %{start: "2026-10-14T10:00"} =
               Enum.find(last_events(lv), &(&1.id == "event-#{standup.id}"))
    end
  end

  test "a group event's registration closes in the zone it was typed in", %{
    conn: conn,
    user: user,
    integration: integration
  } do
    TestMocks.setup_all_mocks()
    venue = insert(:venue, user: user)
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open_panel_draft(lv, integration)
    render_change(new_event_form(lv), %{"group_event" => "true"})

    move_to_new_york(conn)

    lv
    |> new_event_form()
    |> render_submit(%{
      "intent" => "create",
      "max_participants" => "12",
      "group_location" => "venue:#{venue.id}",
      "closes_at" => "2026-10-15T09:00"
    })

    assert [type] = Repo.all(MeetingTypeSchema)
    assert [session] = PlannedSessions.list(type)
    assert session.start_time == ~U[2026-10-15 12:00:00Z]
    assert session.registration_closes_at == ~U[2026-10-15 08:00:00Z]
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
