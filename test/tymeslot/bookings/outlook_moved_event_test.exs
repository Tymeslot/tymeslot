defmodule Tymeslot.Bookings.OutlookMovedEventTest do
  @moduledoc """
  A booking whose Outlook event the host has moved to another of their
  calendars, where Graph gives it another id, before Tymeslot has heard of the
  move. A change to the booking must reach the event where it is now, and not
  leave it behind beside a second one.

  Graph is simulated over the HTTP client (`Tymeslot.Test.FakeOutlookGraph`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.RescheduleRequest
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.FakeOutlookGraph
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    graph = FakeOutlookGraph.start()
    {booking_calendar, other_calendar} = FakeOutlookGraph.calendars()

    %{user: user} = create_always_bookable_profile()

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_email: "host@example.com",
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        access_token_encrypted: Encryption.encrypt("graph-access-token"),
        refresh_token_encrypted: Encryption.encrypt("graph-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: booking_calendar,
        calendar_list: [
          %{
            "id" => booking_calendar,
            "name" => "Calendar",
            "primary" => true,
            "selected" => true
          },
          %{"id" => other_calendar, "name" => "Projects", "selected" => false}
        ]
      )

    meeting = book(user, integration)

    %{
      user: user,
      integration: integration,
      meeting: meeting,
      graph: graph,
      moved_id: FakeOutlookGraph.move(graph, meeting.provider_event_id),
      other_calendar: other_calendar
    }
  end

  test "a rescheduled booking moves the event in the calendar it is in now", ctx do
    before = starts_at(FakeOutlookGraph.event(ctx.graph, ctx.moved_id))
    reschedule(ctx.meeting)

    assert :ok = run(ctx.meeting, "update")

    assert [event] = FakeOutlookGraph.live_events(ctx.graph)
    assert event["id"] == ctx.moved_id
    assert NaiveDateTime.diff(starts_at(event), before) == 3600

    assert %{provider_event_id: moved_id, calendar_path: calendar} = Repo.reload!(ctx.meeting)
    assert {moved_id, calendar} == {ctx.moved_id, ctx.other_calendar}
  end

  test "a search Graph does not answer is made again, and writes no second event", ctx do
    reschedule(ctx.meeting)
    FakeOutlookGraph.fail_searches(ctx.graph, true)

    assert {:snooze, _seconds} = run(ctx.meeting, "update")
    assert [%{"id" => id}] = FakeOutlookGraph.live_events(ctx.graph)
    assert id == ctx.moved_id
    assert Repo.reload!(ctx.meeting).provider_event_id == ctx.meeting.provider_event_id

    FakeOutlookGraph.fail_searches(ctx.graph, false)

    assert :ok = run(ctx.meeting, "update")
    assert [%{"id" => ^id}] = FakeOutlookGraph.live_events(ctx.graph)
    assert Repo.reload!(ctx.meeting).provider_event_id == id
  end

  test "an event deleted after it was moved is written anew", ctx do
    FakeOutlookGraph.delete(ctx.graph, ctx.moved_id)

    assert :ok = run(ctx.meeting, "update")

    assert [event] = FakeOutlookGraph.live_events(ctx.graph)
    assert Repo.reload!(ctx.meeting).provider_event_id == event["id"]
  end

  describe "the event of a cancelled booking" do
    setup ctx do
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      :ok
    end

    test "is deleted from the calendar it is in now", ctx do
      assert :ok = run(ctx.meeting, "delete")
      assert FakeOutlookGraph.live_events(ctx.graph) == []
    end

    test "is looked for again when Graph does not answer the search", ctx do
      FakeOutlookGraph.fail_searches(ctx.graph, true)
      assert {:snooze, _seconds} = run(ctx.meeting, "delete")
      assert [_still_there] = FakeOutlookGraph.live_events(ctx.graph)

      FakeOutlookGraph.fail_searches(ctx.graph, false)
      assert :ok = run(ctx.meeting, "delete")
      assert FakeOutlookGraph.live_events(ctx.graph) == []
    end

    # The host deleted it, and nobody is to be told that it could not be.
    test "is done with when it is gone and a shared calendar refuses the search", ctx do
      FakeOutlookGraph.delete(ctx.graph, ctx.moved_id)
      FakeOutlookGraph.share_refusing_calendar(ctx.graph)

      assert :ok = run(ctx.meeting, "delete")
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is known to be deleted when every calendar says that it has none", ctx do
      FakeOutlookGraph.delete(ctx.graph, ctx.moved_id)

      assert :ok = run(ctx.meeting, "delete")
      assert CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is not taken for deleted when its UID is not known", ctx do
      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(provider_event_ical_uid: nil)
      |> Repo.update!()

      assert :ok = run(ctx.meeting, "delete")
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is done with when the calendar it was booked into is no longer listed", ctx do
      FakeOutlookGraph.delete(ctx.graph, ctx.moved_id)

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(calendar_path: "AAMk-left")
      |> Repo.update!()

      assert :ok = run(ctx.meeting, "delete")
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is deleted where it is, whatever a shared calendar refuses", ctx do
      FakeOutlookGraph.share_refusing_calendar(ctx.graph)

      assert :ok = run(ctx.meeting, "delete")
      assert FakeOutlookGraph.live_events(ctx.graph) == []
    end

    test "is not mistaken for a guest's copy of it", ctx do
      FakeOutlookGraph.delete(ctx.graph, ctx.moved_id)

      FakeOutlookGraph.put(ctx.graph, %{
        "id" => "AAMk-copy",
        "iCalUId" => ctx.meeting.provider_event_ical_uid,
        "isOrganizer" => false,
        "attendees" => [%{"emailAddress" => %{"address" => "host@example.com"}}]
      })

      assert :ok = run(ctx.meeting, "delete")
      assert [%{"id" => "AAMk-copy"}] = FakeOutlookGraph.live_events(ctx.graph)
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end
  end

  describe "a booking cancelled after its replacement event lost its answer" do
    setup ctx do
      assert :ok = run(ctx.meeting, "update")
      meeting = Repo.reload!(ctx.meeting)

      FakeOutlookGraph.lose_next_create_answer(ctx.graph)
      refute replace(meeting) == :ok
      assert [_old, _lost] = FakeOutlookGraph.live_events(ctx.graph)

      meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      %{meeting: meeting}
    end

    test "leaves neither event", ctx do
      assert :ok = run(ctx.meeting, "delete")
      assert FakeOutlookGraph.live_events(ctx.graph) == []
    end

    test "leaves neither when the retry of the replacement comes last", ctx do
      # Its deletion ran while the create was still under way.
      FakeOutlookGraph.delete(ctx.graph, ctx.meeting.provider_event_id)

      assert :ok = replace(ctx.meeting)
      assert FakeOutlookGraph.live_events(ctx.graph) == []
    end
  end

  # The request deletes the event, and the new time writes it again. The booking
  # carries the id of the deleted one until then.
  describe "a booking whose host asked for a new time" do
    setup ctx do
      FakeOutlookGraph.delete(ctx.graph, ctx.moved_id)
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      %{meeting: book(ctx.user, ctx.integration)}
    end

    test "is written to the calendar again when its guest picks one", ctx do
      request_new_time(ctx.meeting)
      assert FakeOutlookGraph.live_events(ctx.graph) == []

      # Nothing is searched for: Tymeslot deleted the event itself, and its UID
      # need not be known, nor every calendar answer.
      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(provider_event_ical_uid: nil)
      |> Repo.update!()

      FakeOutlookGraph.fail_searches(ctx.graph, true)

      pick_new_time(ctx.meeting)
      assert :ok = run(ctx.meeting, "update")
      assert_only_event(ctx)
      refute Repo.reload!(ctx.meeting).provider_event_id == ctx.meeting.provider_event_id
    end

    test "is not cancelled when the calendar then reports the old event deleted", ctx do
      request_new_time(ctx.meeting)
      pick_new_time(ctx.meeting)

      %{provider_event_id: event_id} = brought_back = Repo.reload!(ctx.meeting)
      refute CancellationCheck.cancellable?(brought_back)

      assert :ok =
               ExternalCalendar.apply_external_calendar_change(
                 ctx.integration.id,
                 event_id,
                 nil,
                 :deleted
               )

      assert Repo.reload!(ctx.meeting).status == :confirmed
    end
  end

  defp request_new_time(meeting) do
    assert :ok = RescheduleRequest.send_reschedule_request(meeting)
    assert :ok = run(meeting, "delete")
  end

  defp pick_new_time(meeting) do
    meeting
    |> Repo.reload!()
    |> Changeset.change(reschedule_requested_at: nil)
    |> Repo.update!()
    |> reschedule()
  end

  # What takes a Teams meeting off a booking that moves to another location.
  describe "an event to be replaced" do
    test "is deleted where it is once the new one is written", ctx do
      assert :ok = replace(ctx.meeting)
      assert_only_event(ctx)
      refute Repo.reload!(ctx.meeting).provider_event_id == ctx.moved_id
    end

    test "is deleted by the retry when the search for it was not answered", ctx do
      FakeOutlookGraph.fail_searches(ctx.graph, true)
      assert {:snooze, _seconds} = replace(ctx.meeting)
      assert [_new, _old] = FakeOutlookGraph.live_events(ctx.graph)

      FakeOutlookGraph.fail_searches(ctx.graph, false)
      assert :ok = replace(ctx.meeting)
      assert_only_event(ctx)
    end

    test "is replaced under its new id when the booking has followed it", ctx do
      assert :ok = run(ctx.meeting, "update")
      assert Repo.reload!(ctx.meeting).provider_event_id == ctx.moved_id

      assert :ok = replace(ctx.meeting)
      assert_only_event(ctx)
      refute Repo.reload!(ctx.meeting).provider_event_id == ctx.moved_id
    end

    test "is left alone when nothing says the booking is not on it", ctx do
      ctx.meeting |> Changeset.change(provider_event_ical_uid: nil) |> Repo.update!()

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(provider_event_id: ctx.moved_id)
      |> Repo.update!()

      insert(:provider_calendar_event,
        calendar_integration_id: ctx.meeting.calendar_integration_id,
        calendar_integration: nil,
        provider: "outlook",
        uid: ctx.meeting.provider_event_ical_uid,
        provider_event_id: ctx.meeting.provider_event_id
      )

      assert :ok = replace(%{ctx.meeting | provider_event_ical_uid: nil})
      assert_only_event(ctx)
    end
  end

  defp book(user, integration) do
    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: integration.default_booking_calendar_id
      })

    assert :ok = run(meeting, "create")
    Repo.reload!(meeting)
  end

  defp assert_only_event(ctx) do
    assert [%{"id" => id}] = FakeOutlookGraph.live_events(ctx.graph)
    assert Repo.reload!(ctx.meeting).provider_event_id == id
  end

  # As `Tymeslot.Meetings.VideoRoomRelease` queues it, from the booking as it was.
  defp replace(meeting) do
    perform_job(CalendarEventWorker, %{
      "action" => "replace",
      "meeting_id" => meeting.id,
      "event_id" => meeting.provider_event_id,
      "event_ical_uid" => meeting.provider_event_ical_uid
    })
  end

  defp reschedule(%MeetingSchema{} = meeting) do
    meeting
    |> Changeset.change(
      start_time: DateTime.add(meeting.start_time, 3600, :second),
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()
  end

  defp starts_at(%{"start" => %{"dateTime" => start}}), do: NaiveDateTime.from_iso8601!(start)

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
