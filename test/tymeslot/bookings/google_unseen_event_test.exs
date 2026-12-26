defmodule Tymeslot.Bookings.GoogleUnseenEventTest do
  @moduledoc """
  A Google booking whose event no sync has seen, as those made before syncs
  asked for events outside the booking calendar. What a sync finds then may be
  long past: it cancels nothing and tells no guest, and its host at most once.
  From the first time the event is seen, or written, its changes count.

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
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Repo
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
    integration = FakeGoogleCalendar.integration(user)

    %{
      google: google,
      integration: integration,
      booking_calendar: booking_calendar,
      other_calendar: other_calendar
    }
  end

  describe "in a calendar no sync reads" do
    setup ctx do
      %{meeting: unseen_booking(ctx.integration, ctx.other_calendar)}
    end

    test "stands when its event was deleted long ago, its host told once", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)
      assert :ok = sync(ctx.integration)
      assert :ok = check()

      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      assert_only_host_told(ctx.meeting)

      # Weeks later, with the finished jobs pruned.
      Repo.delete_all(Oban.Job)
      assert :ok = sync(ctx.integration)
      refute_enqueued(worker: CheckGoogleBookingWorker)
      refute_enqueued(worker: EmailWorker)
    end

    test "is not flagged for a time changed long ago, but for one changed since", ctx do
      change_times(ctx, 7200, 7200 + 1800)
      assert :ok = sync(ctx.integration)
      assert :ok = sync(ctx.integration)

      assert %{calendar_sync_status: nil} = unmoved(ctx.meeting)
      refute_enqueued(worker: EmailWorker)

      change_times(ctx, 10_800, 10_800 + 1800)
      assert :ok = sync(ctx.integration)
      assert %{calendar_sync_status: :externally_modified} = unmoved(ctx.meeting)
    end

    test "announces no end changed long ago, but one changed since", ctx do
      ctx.meeting
      |> Changeset.change(seen_calendar_end_time: ctx.meeting.end_time)
      |> Repo.update!()

      change_times(ctx, 0, 5400)
      assert :ok = sync(ctx.integration)
      assert :ok = sync(ctx.integration)
      unmoved(ctx.meeting)
      refute_enqueued(worker: EmailWorker)

      change_times(ctx, 0, 7200)
      assert :ok = sync(ctx.integration)

      assert Repo.reload!(ctx.meeting).end_time ==
               DateTime.add(ctx.meeting.start_time, 7200, :second)
    end

    test "is cancelled when its event is deleted after a sync has seen it", ctx do
      assert :ok = sync(ctx.integration)
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)
      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "is cancelled when its event is deleted after it was written to", ctx do
      assert :ok = run(ctx.meeting, "update")
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)
      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "stands when only a copy of its event leaves the booking calendar", ctx do
      id = ctx.meeting.provider_event_id
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      FakeGoogleCalendar.put_copy(ctx.google, ctx.booking_calendar, event)
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, id)
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, id)

      assert :ok = sync(ctx.integration)

      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      assert_only_host_told(ctx.meeting)
    end

    test "is checked again when the host's notice cannot be queued", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)
      assert :ok = sync(ctx.integration)
      assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)

      JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :refused, fn ->
        assert {:snooze, _seconds} = perform_job(CheckGoogleBookingWorker, job.args)
      end)

      assert Repo.reload!(ctx.meeting).missing_event_notice == nil
      refute_enqueued(worker: EmailWorker)

      assert :ok = check()
      assert_only_host_told(ctx.meeting)
    end

    test "has its host told once when the account has long lost the calendar", ctx do
      FakeGoogleCalendar.lose_calendar(ctx.google, ctx.other_calendar)
      assert :ok = sync(ctx.integration)
      assert :ok = check()
      assert_only_host_told(ctx.meeting)

      Repo.delete_all(Oban.Job)
      assert :ok = sync(ctx.integration)
      refute_enqueued(worker: CheckGoogleBookingWorker)
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
    end
  end

  test "is followed to where its event was moved long ago, at the time it has there", ctx do
    meeting = unseen_booking(ctx.integration, ctx.booking_calendar)
    FakeGoogleCalendar.move(ctx.google, meeting.provider_event_id)
    FakeGoogleCalendar.forget_reported(ctx.google)
    change_times(Map.put(ctx, :meeting, meeting), 7200, 7200 + 1800)

    # The booking names a colleague's calendar, which has lost the event.
    shared = FakeGoogleCalendar.share_calendar(ctx.google)
    meeting |> Changeset.change(calendar_path: shared) |> Repo.update!()

    assert :ok = sync(ctx.integration)
    assert :ok = check()

    assert %{calendar_path: path, calendar_sync_status: nil} = unmoved(meeting)
    assert path == ctx.other_calendar
    refute_enqueued(worker: EmailWorker)

    # Found there, it has been seen.
    FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, meeting.provider_event_id)
    assert :ok = sync(ctx.integration)
    assert :ok = check()
    assert Repo.reload!(meeting).status == :cancelled
  end

  test "is cancelled when a listing had its event before it was deleted", ctx do
    list = Enum.map(ctx.integration.calendar_list, &%{Map.from_struct(&1) | selected: true})
    integration = ctx.integration |> Changeset.change(calendar_list: list) |> Repo.update!()
    meeting = unseen_booking(integration, ctx.other_calendar)

    assert :ok = sync(integration)
    FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, meeting.provider_event_id)
    assert :ok = sync(integration)
    assert :ok = check()
    assert Repo.reload!(meeting).status == :cancelled
  end

  # Until a delta reports it gone, the event stood there.
  describe "in the booking calendar" do
    setup ctx do
      %{meeting: unseen_booking(ctx.integration, ctx.booking_calendar)}
    end

    test "is cancelled when the calendar reports the event deleted", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "is cancelled later when another calendar gave no answer at first", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      assert :ok = sync(ctx.integration)

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "takes the new end of an event made longer as it was moved", ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)

      ctx.meeting
      |> Changeset.change(seen_calendar_end_time: ctx.meeting.end_time)
      |> Repo.update!()

      change_times(ctx, 0, 5400)

      assert :ok = sync(ctx.integration)

      assert Repo.reload!(ctx.meeting).end_time ==
               DateTime.add(ctx.meeting.start_time, 5400, :second)
    end
  end

  # Written by Tymeslot before it kept what it has seen.
  defp unseen_booking(integration, calendar) do
    meeting =
      insert_meeting_for_user(Repo.preload(integration, :user).user, %{
        calendar_integration_id: integration.id,
        calendar_path: calendar
      })

    assert :ok = run(meeting, "create")
    meeting = Repo.reload!(meeting)
    assert meeting.seen_calendar_event_id == meeting.provider_event_id
    meeting |> Changeset.change(seen_calendar_event_id: nil) |> Repo.update!()
  end

  # The host's change to the event, in seconds from the meeting's start.
  defp change_times(ctx, from, to) do
    at = fn seconds ->
      %{"dateTime" => ctx.meeting.start_time |> DateTime.add(seconds) |> DateTime.to_iso8601()}
    end

    FakeGoogleCalendar.change(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id, %{
      "start" => at.(from),
      "end" => at.(to)
    })
  end

  defp unmoved(meeting) do
    current = Repo.reload!(meeting)

    assert {current.status, current.start_time, current.end_time} ==
             {meeting.status, meeting.start_time, meeting.end_time}

    current
  end

  defp assert_only_host_told(meeting) do
    assert [%{args: args}] = all_enqueued(worker: EmailWorker)
    assert %{"action" => "send_external_booking_change", "discrepancy" => "deleted"} = args
    assert args["meeting_id"] == meeting.id
  end

  defp sync(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    SyncCycle.run(loaded)
  end

  defp check do
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
    result = perform_job(CheckGoogleBookingWorker, job.args)
    Repo.delete!(job)
    result
  end

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
