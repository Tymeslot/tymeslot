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

    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: booking_calendar
      })

    assert :ok = run(meeting, "create")
    %{provider_event_id: event_id} = Repo.reload!(meeting)

    %{
      meeting: Repo.reload!(meeting),
      graph: graph,
      moved_id: FakeOutlookGraph.move(graph, event_id),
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
    end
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
