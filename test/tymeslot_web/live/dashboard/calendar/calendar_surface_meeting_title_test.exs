defmodule TymeslotWeb.Dashboard.Calendar.CalendarSurfaceMeetingTitleTest do
  @moduledoc """
  The title of a Tymeslot meeting booked from the side panel's New event
  state: shorter than a plain calendar event's, refused when the organiser
  types one past the limit, and cut to fit when it is built from the guest's
  name.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :meetings
  @moduletag :live

  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.CalendarSurfaceHelpers

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  @task_timeout 5_000

  setup %{conn: conn} do
    context = owner(conn)
    forward_creates(self())
    context
  end

  test "past the meeting's limit is refused as such, and the rest of the form is kept", %{
    conn: conn,
    integration: integration
  } do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open_meeting_draft(lv, integration)
    tick_meeting(lv)
    trace_surface(lv)
    title = String.duplicate("a", 256)

    book_meeting(lv, %{"title" => title, "description" => "Bring the Q3 numbers."})

    assert has_element?(
             lv,
             "#calendar-panel [role=status]",
             "The title is too long for a meeting. Keep it to 255 characters or fewer."
           )

    refute_receive {:trace, _pid, :receive, {:execute_create_ad_hoc_meeting, _request, _params}},
                   100

    assert has_element?(lv, ~s|#calendar-panel-new-title[value="#{title}"]|)
    assert has_element?(lv, ~s|#calendar-panel-meeting-guest-name[value="Ada Lovelace"]|)
    assert has_element?(lv, "#calendar-panel-new-description", "Bring the Q3 numbers.")
    assert has_element?(lv, "#calendar-panel-create:not([disabled])")
  end

  test "at the meeting's limit is booked whole", %{conn: conn, integration: integration} do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open_meeting_draft(lv, integration)
    tick_meeting(lv)
    title = String.duplicate("a", 255)

    book_meeting(lv, %{"title" => title})

    meeting = eventually(fn -> Repo.one(MeetingSchema) end, timeout: @task_timeout)
    assert %{title: ^title, summary: ^title, meeting_type: ^title} = meeting

    eventually(fn -> render(lv) =~ "Meeting created and invitation sent" end,
      timeout: @task_timeout
    )
  end

  test "left blank is built from the guest's name, cut to fit when the name is long", %{
    conn: conn,
    integration: integration
  } do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open_meeting_draft(lv, integration)
    tick_meeting(lv)
    name = String.duplicate("a", 255)

    book_meeting(lv, %{"guest_name" => name})

    meeting = eventually(fn -> Repo.one(MeetingSchema) end, timeout: @task_timeout)
    assert meeting.attendee_name == name
    assert meeting.title == "Meeting with " <> String.duplicate("a", 242)

    eventually(fn -> render(lv) =~ "Meeting created and invitation sent" end,
      timeout: @task_timeout
    )
  end

  test "of a plain event may still run to 500 characters", %{
    conn: conn,
    integration: integration
  } do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open_meeting_draft(lv, integration, %{"guests" => []})
    title = String.duplicate("a", 500)

    render_submit(new_event_form(lv), %{"intent" => "create", "title" => title})

    assert_receive {:provider_call, _pid, %{summary: ^title}}, @task_timeout
  end
end
