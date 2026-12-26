defmodule Tymeslot.Bookings.RescheduleCompositionTest do
  @moduledoc """
  Composition tests for `Tymeslot.Bookings.Reschedule.execute/4`. The
  existing `reschedule_test.exs` covers the success/policy/validation
  branches on the meeting row itself; this module fills the job-chain
  gap — a successful reschedule must enqueue the downstream
  CalendarEventWorker ("update") and webhook/Telegram jobs, and a
  conflict must roll back the time write rather than silently leaving
  the meeting in the new slot.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  setup :verify_on_exit!

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.UUID
  alias Tymeslot.Availability.WeeklySchedule
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Repo
  alias Tymeslot.Telegram.TelegramIntegrationSchema
  alias Tymeslot.TestMocks
  alias Tymeslot.Webhooks.WebhookSchema
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.WebhookWorker

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      telegram_notifications_allowed: true,
      telegram_shared_bot: false
    )

    TestMocks.setup_email_mocks()

    # The reschedule submit re-reads the host's connected calendars

    # (`Tymeslot.Bookings.CalendarCheck`); these tests are about a host with

    # nothing else in their diary.

    TestMocks.stub_no_calendar_events()

    user = insert(:user)
    profile = insert(:profile, user: user, timezone: "Europe/Berlin")

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        buffer_before_minutes: 15,
        buffer_after_minutes: 15
      )

    # Reschedule now refuses a time the organiser's schedule doesn't offer
    # (mirroring booking creation), so these job-chain tests, which pick
    # `future_datetime/2` (a fixed mid-day time), need a schedule that
    # offers every hour of every day.
    for day_of_week <- 1..7 do
      {:ok, _day} =
        WeeklySchedule.create_day_availability(schedule.id, day_of_week, %{
          is_available: true,
          start_time: ~T[00:00:00],
          end_time: ~T[23:59:00]
        })
    end

    insert(:webhook, user: user, events: ["meeting.rescheduled"])
    insert(:telegram_integration, user: user, events: ["meeting.rescheduled"])

    meeting = insert_future_meeting(user)

    %{user: user, profile: profile, meeting: meeting}
  end

  describe "execute/4 success chain" do
    test "persists the new time and enqueues the calendar update job", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(5, :day))

      assert {:ok, updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      assert updated.id == meeting.id
      refute DateTime.compare(updated.start_time, meeting.start_time) == :eq

      assert [calendar_job] = all_enqueued(worker: CalendarEventWorker)
      assert calendar_job.args["action"] == "update"
      assert calendar_job.args["meeting_id"] == meeting.id
    end

    test "enqueues webhook and Telegram jobs for reschedule", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(5, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      run_channel_fanout()
      assert [webhook_job] = all_enqueued(worker: WebhookWorker)
      assert webhook_job.args["event_type"] == "meeting.rescheduled"
      assert webhook_job.args["meeting_id"] == meeting.id

      assert [telegram_job] = all_enqueued(worker: TelegramWorker)
      assert telegram_job.args["event_type"] == "meeting.rescheduled"
      assert telegram_job.args["meeting_id"] == meeting.id
    end
  end

  describe "execute/4 full cascade parity" do
    # Reschedule's public guarantee is that every channel the user has
    # configured for meeting changes fires exactly once: calendar
    # provider, email recipients, webhook subscribers, Telegram chat.
    # Dropping any one of those channels silently (e.g. a refactor that
    # moves Dispatcher.dispatch outside of Events.meeting_rescheduled/2)
    # would be invisible via unit tests but user-breaking. This test
    # pins the union — all four channels surface a reschedule event
    # when the user has opted into each.

    test "fires calendar job + email send + webhook + Telegram in a single execute/4", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(7, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      assert [%{args: %{"action" => "update", "meeting_id" => mid}}] =
               all_enqueued(worker: CalendarEventWorker)

      assert mid == meeting.id

      # The reschedule notices go out from their own email job.
      assert [_notices] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_reschedule_emails", "meeting_id" => mid}
               )

      run_channel_fanout()

      assert [%{args: %{"event_type" => "meeting.rescheduled", "meeting_id" => ^mid}}] =
               all_enqueued(worker: WebhookWorker)

      assert [%{args: %{"event_type" => "meeting.rescheduled", "meeting_id" => ^mid}}] =
               all_enqueued(worker: TelegramWorker)
    end

    test "with no webhook or Telegram integration the email + calendar channels still fire", %{
      user: user,
      meeting: meeting
    } do
      # Drops the opt-in rows seeded in the top-level setup so the user
      # has only the core email + calendar channels wired. The reschedule
      # must still fire both of those, and must not enqueue phantom
      # webhook/Telegram jobs for channels the user never configured.
      # Sandbox isolation keeps the delete_all scoped to this test.
      Repo.delete_all(WebhookSchema)
      Repo.delete_all(TelegramIntegrationSchema)

      new_params = reschedule_params_for(future_datetime(8, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      assert [_calendar_job] = all_enqueued(worker: CalendarEventWorker)

      assert [_notices] =
               all_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})

      run_channel_fanout()
      assert all_enqueued(worker: WebhookWorker) == []
      assert all_enqueued(worker: TelegramWorker) == []
    end
  end

  describe "execute/4 rollback" do
    test "rolls back the time update when the new slot conflicts with another meeting", %{
      user: user,
      meeting: meeting
    } do
      blocker_start = future_datetime(5, :day)
      _blocker = insert_meeting_at(user, blocker_start)

      original_start = meeting.start_time
      new_params = reschedule_params_for(blocker_start)

      assert {:error, _reason} = Reschedule.execute(meeting.uid, new_params, user.id)

      {:ok, reloaded} = MeetingQueries.get_meeting_by_uid(meeting.uid)
      assert DateTime.compare(reloaded.start_time, original_start) == :eq
      assert all_enqueued(worker: CalendarEventWorker) == []
    end
  end

  # ----- helpers -----

  defp insert_future_meeting(user) do
    start_time = future_datetime(3, :day)

    insert(:meeting,
      uid: UUID.generate(),
      organizer_user_id: user.id,
      organizer_email: "organiser-#{user.id}@example.com",
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute),
      duration: 30,
      status: :confirmed
    )
  end

  defp insert_meeting_at(user, start_time) do
    insert(:meeting,
      uid: UUID.generate(),
      organizer_user_id: user.id,
      organizer_email: "organiser-#{user.id}@example.com",
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute),
      duration: 30,
      status: :confirmed
    )
  end

  # Only the date comes from the clock; the time of day is pinned. The open
  # schedule's slots are a fixed grid generated in 30-minute steps from local
  # midnight, and only a start with room for the full duration is offered, so
  # the 00:00-23:59 window yields 00:00 to 23:00 and 23:30 is never available.
  # Deriving the time of day from `DateTime.utc_now()` therefore missed the
  # grid twice over: on an unaligned minute or second, and whenever the run
  # fell in the last half hour of the target's local day. Both make the
  # reschedule's own schedule check (`Bookings.ScheduleCheck`) refuse the
  # target with `{:error, :slot_taken}`. A pinned mid-day time is independent
  # of the grid's shape, so no fixture change can reintroduce either.
  defp future_datetime(amount, unit) do
    future = DateTime.add(DateTime.utc_now(), amount, unit)

    %{future | hour: 10, minute: 0, second: 0, microsecond: {0, 0}}
  end

  defp reschedule_params_for(%DateTime{} = target_utc) do
    in_berlin = DateTime.shift_zone!(target_utc, "Europe/Berlin")

    %{
      date: Date.to_iso8601(DateTime.to_date(in_berlin)),
      time: time_string(in_berlin),
      duration: "30min",
      user_timezone: "Europe/Berlin"
    }
  end

  defp time_string(%DateTime{hour: h, minute: m}) do
    "#{pad(h)}:#{pad(m)}"
  end

  defp pad(n) when n < 10, do: "0#{n}"
  defp pad(n), do: Integer.to_string(n)
end
