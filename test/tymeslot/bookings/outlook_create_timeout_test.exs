defmodule Tymeslot.Bookings.OutlookCreateTimeoutTest do
  @moduledoc """
  A booking's Outlook event create whose answer is lost: Microsoft Graph
  writes the event, but the response arrives after Tymeslot's receive timeout
  (or the worker's deadline), so the job never learns the event's id and
  retries. The retry must find the event the lost attempt wrote rather than
  write a second copy, which the host would see twice and an attendee would
  be invited to twice.

  Graph is simulated over the HTTP client (`Tymeslot.Test.FakeOutlookGraph`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.FakeOutlookGraph
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    %{user: user} = create_always_bookable_profile()
    {booking_calendar, _other} = FakeOutlookGraph.calendars()

    insert(:calendar_integration,
      user: user,
      provider: "outlook",
      oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
      access_token_encrypted: Encryption.encrypt("graph-access-token"),
      refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      default_booking_calendar_id: booking_calendar
    )

    meeting_type =
      insert(:meeting_type, user: user, name: "Consultation", duration_minutes: 30)

    # Booked against the stubbed calendar, so only the calendar job reaches
    # the simulated Graph.
    meeting = book(user, meeting_type)

    %{meeting: meeting, graph: FakeOutlookGraph.start()}
  end

  test "a create whose answer was lost is not written a second time on retry", %{
    meeting: meeting,
    graph: graph
  } do
    FakeOutlookGraph.lose_next_create_answer(graph)

    refute run_create(meeting, 1) == :ok
    assert [lost] = FakeOutlookGraph.live_events(graph)

    assert :ok = run_create(meeting, 2)

    assert [event] = FakeOutlookGraph.live_events(graph)
    assert event["id"] == lost["id"]
    assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == lost["id"]
  end

  test "an event deleted from Outlook is written anew, not answered with the deleted one", %{
    meeting: meeting,
    graph: graph
  } do
    assert :ok = run_create(meeting, 1)
    assert [first] = FakeOutlookGraph.live_events(graph)

    FakeOutlookGraph.delete(graph, first["id"])

    assert :ok =
             perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "update"})

    assert [second] = FakeOutlookGraph.live_events(graph)
    assert second["id"] != first["id"]
    assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == second["id"]
  end

  test "a meeting moved while the answer was lost is written at its new time", %{
    meeting: meeting,
    graph: graph
  } do
    FakeOutlookGraph.lose_next_create_answer(graph)
    refute run_create(meeting, 1) == :ok

    moved_start = DateTime.add(meeting.start_time, 3600, :second)

    meeting
    |> Changeset.change(
      start_time: moved_start,
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()

    assert :ok = run_create(meeting, 2)

    recorded = Repo.get!(MeetingSchema, meeting.id).provider_event_id
    assert %{"start" => %{"dateTime" => start}} = FakeOutlookGraph.event(graph, recorded)
    assert String.starts_with?(start, Calendar.strftime(moved_start, "%Y-%m-%dT%H:%M"))
  end

  test "a video link attached while the answer was lost lands on the one event", %{
    meeting: meeting,
    graph: graph
  } do
    FakeOutlookGraph.lose_next_create_answer(graph)
    refute run_create(meeting, 1) == :ok

    # The room's own update runs before the create's retry: it finds no
    # recorded event and recovers by creating one, with the link in its body,
    # which Graph must answer with the event the lost create wrote.
    room_url = "https://meet.example.com/room-1"

    meeting
    |> Changeset.change(location_kind: :video, meeting_url: room_url)
    |> Repo.update!()

    assert :ok =
             perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "update"})

    assert :ok = run_create(meeting, 2)

    assert [event] = FakeOutlookGraph.live_events(graph)
    assert Repo.get!(MeetingSchema, meeting.id).provider_event_id == event["id"]
    assert %{"location" => %{"displayName" => ^room_url}} = event
  end

  defp book(user, meeting_type) do
    params = %{
      form_data: %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""},
      meeting_params: %{
        date: Date.add(Date.utc_today(), 2),
        time: "14:00",
        duration: "30min",
        user_timezone: "Europe/London",
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id
      }
    }

    assert {:ok, booked} = Orchestrator.submit_booking(params, organizer_user_id: user.id)
    booked
  end

  defp run_create(meeting, attempt) do
    perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "create"},
      attempt: attempt
    )
  end
end
