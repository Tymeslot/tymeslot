defmodule Tymeslot.Bookings.GoogleMovedEventTest do
  @moduledoc """
  A booking whose Google event the host has moved to another of their
  calendars. The booking stands, its guest is told nothing, and what changes
  about it later reaches the event where it is now.

  Google is simulated over the HTTP client (`Tymeslot.Test.FakeGoogleCalendar`).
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
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.FakeGoogleCalendar
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.CheckGoogleBookingWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    google = FakeGoogleCalendar.start()
    {booking_calendar, other_calendar} = FakeGoogleCalendar.calendars()

    %{user: user} = create_always_bookable_profile()

    # The other calendar is not selected, so no sync reads it.
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        google_sync_token: "valid-token",
        oauth_scope: "https://www.googleapis.com/auth/calendar",
        access_token_encrypted: Encryption.encrypt("google-access-token"),
        refresh_token_encrypted: Encryption.encrypt("google-refresh-token"),
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        default_booking_calendar_id: booking_calendar,
        calendar_list: [
          %{"id" => booking_calendar, "name" => "Host", "primary" => true, "selected" => true},
          %{"id" => other_calendar, "name" => "Projects", "selected" => false}
        ]
      )

    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: booking_calendar
      })

    assert :ok = run(meeting, "create")

    %{
      google: google,
      integration: integration,
      meeting: Repo.reload!(meeting),
      booking_calendar: booking_calendar,
      other_calendar: other_calendar
    }
  end

  describe "a sync that finds the event gone from the booking calendar" do
    test "keeps the booking and follows the event, which later changes reach", ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)

      meeting = Repo.reload!(ctx.meeting)
      assert meeting.status == ctx.meeting.status
      assert meeting.calendar_path == ctx.other_calendar
      assert meeting.provider_event_id == ctx.meeting.provider_event_id
      refute_enqueued(worker: EmailWorker)

      reschedule(meeting)
      assert :ok = run(meeting, "update")
      assert [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar
      assert starts_at(event) == Repo.reload!(meeting).start_time

      # The cancellation is read again, as after a sync cut short.
      assert :ok = sync(ctx.integration)
      assert Repo.reload!(meeting).status == ctx.meeting.status

      meeting |> Repo.reload!() |> Changeset.change(status: :cancelled) |> Repo.update!()
      assert :ok = run(meeting, "delete")
      assert FakeGoogleCalendar.live_events(ctx.google) == []
    end

    test "takes the new end of an event made longer as it was moved", ctx do
      id = ctx.meeting.provider_event_id
      FakeGoogleCalendar.move(ctx.google, id)
      new_end = DateTime.add(ctx.meeting.end_time, 900, :second)

      FakeGoogleCalendar.change(ctx.google, ctx.other_calendar, id, %{
        "end" => %{"dateTime" => DateTime.to_iso8601(new_end)}
      })

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).end_time == new_end
    end

    test "cancels the booking when no calendar has the event", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "cancels the booking when only a guest's copy of the event is left", ctx do
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      shared = FakeGoogleCalendar.share_calendar(ctx.google)
      FakeGoogleCalendar.put_copy(ctx.google, shared, event)
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, event["id"])

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "keeps the booking, and looks for its event again, when a calendar gives no answer",
         ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      assert :ok = sync(ctx.integration)
      assert {:snooze, _seconds} = check()
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      assert Repo.reload!(ctx.meeting).calendar_path == ctx.booking_calendar

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      assert :ok = check()
      assert Repo.reload!(ctx.meeting).calendar_path == ctx.other_calendar
      refute_enqueued(worker: EmailWorker)
    end

    test "cancels the booking later when the event was deleted and a calendar gave no answer",
         ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    # The host's new event must block its time whatever becomes of the booking.
    test "takes in the account's other changes while a calendar gives no answer", ctx do
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      new = Map.merge(event, %{"id" => "dentist", "iCalUID" => "dentist@google.com"})
      FakeGoogleCalendar.put_copy(ctx.google, ctx.booking_calendar, new)
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, event["id"])
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      assert :ok = sync(ctx.integration)

      assert {:ok, _row} =
               ProviderCalendarEventQueries.get_by_uid(ctx.integration.id, "dentist@google.com")

      assert reload(ctx.integration).google_sync_token == "next-token"
    end

    test "keeps the booking and asks its host to look when no answer comes for three days",
         ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      assert :ok = sync(ctx.integration)

      assert {:snooze, _seconds} = check(inserted_at: hours_ago(71))
      refute_enqueued(worker: EmailWorker)

      assert :ok = check(inserted_at: hours_ago(72))
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status

      assert_enqueued(
        worker: EmailWorker,
        args: %{"meeting_id" => ctx.meeting.id, "discrepancy" => "deleted"}
      )
    end

    test "leaves alone a booking that has another event by the time it is looked for", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      assert :ok = sync(ctx.integration)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      ctx.meeting |> Changeset.change(provider_event_id: "rewritten") |> Repo.update!()

      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
    end

    test "reads the cancellation again when the check could not be queued", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(CheckGoogleBookingWorker),
        :refused,
        fn -> assert {:error, _reason} = sync(ctx.integration) end
      )

      assert reload(ctx.integration).google_sync_token == "valid-token"
    end

    test "keeps the booking and asks its host to look when a calendar refuses to say", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      assert :ok = sync(ctx.integration)
      assert reload(ctx.integration).google_sync_token == "next-token"
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      assert_enqueued(worker: EmailWorker)
    end
  end

  describe "a change made before a sync has heard of the move" do
    setup ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
      :ok
    end

    test "moves the event in the calendar it is in now, and writes no second one", ctx do
      reschedule(ctx.meeting)

      assert :ok = run(ctx.meeting, "update")

      assert [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar
      meeting = Repo.reload!(ctx.meeting)
      assert starts_at(event) == meeting.start_time
      assert meeting.calendar_path == ctx.other_calendar

      # The sync then finds the booking where its event is.
      assert :ok = sync(ctx.integration)
      assert Repo.reload!(meeting).status == ctx.meeting.status
    end

    test "is made again, and writes no second event, when a calendar gives no answer", ctx do
      reschedule(ctx.meeting)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      refute run(ctx.meeting, "update") == :ok
      assert [{calendar, _event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      assert :ok = run(ctx.meeting, "update")
      assert [{^calendar, _event}] = FakeGoogleCalendar.live_events(ctx.google)
    end

    test "writes the event anew when it was deleted after the move", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)
      reschedule(ctx.meeting)

      assert :ok = run(ctx.meeting, "update")

      assert [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.booking_calendar
      assert Repo.reload!(ctx.meeting).provider_event_id == event["id"]
    end

    test "deletes the event of a cancelled booking where it is", ctx do
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = run(ctx.meeting, "delete")
      assert FakeGoogleCalendar.live_events(ctx.google) == []
    end

    test "deletes no guest's copy of the event of a cancelled booking", ctx do
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      shared = FakeGoogleCalendar.share_calendar(ctx.google)
      FakeGoogleCalendar.put_copy(ctx.google, shared, event)
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, event["id"])
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = run(ctx.meeting, "delete")
      assert [{^shared, _event}] = FakeGoogleCalendar.live_events(ctx.google)
    end
  end

  describe "the event of a cancelled booking its host deleted" do
    setup ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      :ok
    end

    # Nobody is to be told that an event already gone could not be deleted.
    test "is done with though another calendar refuses to say", ctx do
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      assert :ok = run(ctx.meeting, "delete")
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is known to be deleted when every calendar says that it has none", ctx do
      assert :ok = run(ctx.meeting, "delete")
      assert CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is asked about again when another calendar gives no answer", ctx do
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      refute run(ctx.meeting, "delete") == :ok

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
      assert :ok = run(ctx.meeting, "delete")
    end
  end

  # The request deletes the event, and the new time writes it again.
  describe "a booking whose host asked for a new time" do
    test "has no second event written when nothing proves the first deleted", ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      assert :ok = RescheduleRequest.send_reschedule_request(ctx.meeting)
      assert :ok = run(ctx.meeting, "delete")

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(reschedule_requested_at: nil)
      |> Repo.update!()
      |> reschedule()

      refute run(ctx.meeting, "update") == :ok
      assert [{calendar, _event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar

      # The calendar can be searched again, and the event is found there.
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
      assert :ok = run(ctx.meeting, "update")
      assert [{^calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert starts_at(event) == Repo.reload!(ctx.meeting).start_time
    end
  end

  defp sync(integration), do: integration |> reload() |> SyncCycle.run()

  defp check(opts \\ []) do
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
    result = perform_job(CheckGoogleBookingWorker, job.args, opts)
    unless match?({:snooze, _seconds}, result), do: Repo.delete!(job)
    result
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)

  defp reload(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    loaded
  end

  defp reschedule(meeting) do
    meeting
    |> Changeset.change(
      start_time: DateTime.add(meeting.start_time, 3600, :second),
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()
  end

  defp starts_at(event) do
    {:ok, start, _offset} = DateTime.from_iso8601(event["start"]["dateTime"])
    DateTime.truncate(start, :second)
  end

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
