defmodule Tymeslot.Bookings.OutlookCreateTimeoutTest do
  @moduledoc """
  A booking's Outlook event create whose answer is lost: Microsoft Graph
  writes the event, but the response arrives after Tymeslot's receive timeout
  (or the worker's deadline), so the job never learns the event's id and
  retries. The retry must find the event the lost attempt wrote rather than
  write a second copy, which the host would see twice and an attendee would
  be invited to twice. A booking cancelled before any retry must not leave the
  event behind.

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
  alias Tymeslot.Integrations.Calendar.Outlook.TymeslotFingerprint
  alias Tymeslot.Meetings.CalendarEventMapping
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

    integration =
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
    # the simulated Graph. That calendar names no integration, as a real one does
    # when the booking is made.
    meeting =
      user
      |> book(meeting_type)
      |> Changeset.change(
        calendar_integration_id: integration.id,
        calendar_path: booking_calendar
      )
      |> Repo.update!()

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

  test "a booking whose create was given up is written by its next change", ctx do
    ctx.meeting |> Changeset.change(title: "Renamed") |> Repo.update!()

    assert :ok =
             perform_job(CalendarEventWorker, %{
               "meeting_id" => ctx.meeting.id,
               "action" => "update"
             })

    assert [%{"id" => id}] = FakeOutlookGraph.live_events(ctx.graph)
    assert Repo.reload!(ctx.meeting).provider_event_id == id
    assert [{:post, _path}] = FakeOutlookGraph.written(ctx.graph)
  end

  describe "a booking cancelled after its create lost its answer" do
    setup %{meeting: meeting, graph: graph} do
      FakeOutlookGraph.put(graph, %{"id" => "AAMk-own", "subject" => "The host's own"})
      FakeOutlookGraph.lose_next_create_answer(graph)
      refute run_create(meeting, 1) == :ok

      meeting |> Repo.reload!() |> Changeset.change(status: :cancelled) |> Repo.update!()
      :ok
    end

    test "leaves no event in the calendar, and the host's others alone", ctx do
      assert [_own, lost] =
               ctx.graph |> FakeOutlookGraph.live_events() |> Enum.sort_by(& &1["start"])

      assert lost["id"] != "AAMk-own"

      assert :ok = run_delete(ctx.meeting)
      assert ["AAMk-own"] = live_ids(ctx.graph)

      # The booking's own UID is no Graph id, and is not sent as one.
      deletes = for {:delete, path} <- FakeOutlookGraph.written(ctx.graph), do: List.last(path)
      assert deletes == [lost["id"]]
    end

    test "has the event deleted where the host has moved it", ctx do
      [lost_id] = live_ids(ctx.graph) -- ["AAMk-own"]
      FakeOutlookGraph.move(ctx.graph, lost_id)

      assert :ok = run_delete(ctx.meeting)
      assert ["AAMk-own"] = live_ids(ctx.graph)
    end

    test "leaves no event where Graph refuses to search one calendar by the mark", ctx do
      FakeOutlookGraph.refuse_mark_filter(ctx.graph, [:calendars])

      assert :ok = run_delete(ctx.meeting)
      assert ["AAMk-own"] = live_ids(ctx.graph)
    end

    test "is done with where Graph refuses to search by the mark at all", ctx do
      FakeOutlookGraph.refuse_mark_filter(ctx.graph, [:mailbox, :calendars])

      assert :ok = run_delete(ctx.meeting)
      assert length(live_ids(ctx.graph)) == 2
    end

    test "has the event looked for again when the search was not answered", ctx do
      FakeOutlookGraph.fail_searches(ctx.graph, true)
      assert {:snooze, _seconds} = run_delete(ctx.meeting)
      assert length(live_ids(ctx.graph)) == 2

      FakeOutlookGraph.fail_searches(ctx.graph, false)
      assert :ok = run_delete(ctx.meeting)
      assert ["AAMk-own"] = live_ids(ctx.graph)
    end

    test "keeps the event of another booking whose create lost its answer too", ctx do
      [lost_id] = live_ids(ctx.graph) -- ["AAMk-own"]
      other = Map.merge(FakeOutlookGraph.event(ctx.graph, lost_id), %{"id" => "AAMk-other"})

      FakeOutlookGraph.put(
        ctx.graph,
        Map.put(other, "singleValueExtendedProperties", [
          %{
            "id" => TymeslotFingerprint.creation_property_id(),
            "value" => TymeslotFingerprint.creation_mark("another create")
          }
        ])
      )

      assert :ok = run_delete(ctx.meeting)
      assert ["AAMk-other", "AAMk-own"] = Enum.sort(live_ids(ctx.graph))
    end
  end

  describe "a guest's copy that came with the mark of a create" do
    test "is not deleted", ctx do
      key = CalendarEventMapping.creation_key(ctx.meeting)

      FakeOutlookGraph.put(ctx.graph, %{
        "id" => "AAMk-copy",
        "isOrganizer" => false,
        "attendees" => [%{"emailAddress" => %{"address" => "ada@example.com"}}],
        "singleValueExtendedProperties" => [
          %{
            "id" => TymeslotFingerprint.creation_property_id(),
            "value" => TymeslotFingerprint.creation_mark(key)
          }
        ]
      })

      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = run_delete(ctx.meeting)
      assert ["AAMk-copy"] = live_ids(ctx.graph)
    end
  end

  test "a cancelled booking whose event was never written has nothing to delete", ctx do
    ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
    assert :ok = run_delete(ctx.meeting)
    assert FakeOutlookGraph.written(ctx.graph) == []
  end

  defp live_ids(graph), do: graph |> FakeOutlookGraph.live_events() |> Enum.map(& &1["id"])

  defp run_delete(meeting),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "delete"})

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
