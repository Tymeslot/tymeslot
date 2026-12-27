defmodule Tymeslot.Bookings.RescheduleNotificationsIntegrationTest do
  @moduledoc """
  End-to-end coverage of the notification half of `Reschedule.execute/4`, run
  against the **real** email service rather than the Mox double.

  Issue #76: the reschedule payload was built by a different builder than the
  one every email template is written against, so rendering the attendee email
  raised a `KeyError` on a key the payload never carried. The raise escaped
  `Notifications.Events.meeting_rescheduled/2` before it reached the webhook,
  Telegram and Slack dispatches, so an attendee rescheduling through their own
  link silently lost every downstream channel — and the booking LiveView died
  on the error instead of rendering the confirmation.

  Mocking the email service is exactly what hid it: the templates never ran.
  These tests render for real, and pin the containment that keeps one failed
  channel from silencing the rest.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.UUID
  alias Oban.Job
  alias Tymeslot.Availability.WeeklySchedule
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Jobs.DeliveryClaims.DeliveryClaimQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.EmailHandlers
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.TelegramWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.WebhookWorker

  setup :verify_on_exit!

  # Stands in for any template failure the payload can provoke: the send path
  # raises rather than returning `{:error, _}`, which is what made issue #76
  # take the other channels down with it.
  defmodule RaisingEmailService do
    @spec send_reschedule_email_to_organizer(String.t(), map()) :: no_return()
    def send_reschedule_email_to_organizer(_email, _content) do
      raise KeyError, key: :reminders_summary, term: %{}
    end

    @spec send_reschedule_email_to_attendee(String.t(), map()) :: no_return()
    def send_reschedule_email_to_attendee(_email, _content) do
      raise KeyError, key: :reminders_summary, term: %{}
    end
  end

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

    # The real service, so the templates actually render.
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    user = insert(:user)
    profile = insert(:profile, user: user, timezone: "Europe/Berlin")

    # The booking policy lives on the schedule now, not the profile; these tests
    # only need one to exist so the reschedule resolves a policy at all. It
    # must offer every hour of every day: reschedule now refuses a time the
    # organiser's schedule doesn't offer, and these tests pick
    # `future_datetime/2`, a fixed mid-day time.
    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        buffer_before_minutes: 15,
        buffer_after_minutes: 15
      )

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

  describe "execute/4 with the real email service" do
    test "renders and delivers a reschedule email to each party", %{user: user, meeting: meeting} do
      new_params = reschedule_params_for(future_datetime(5, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      delivered = delivered_emails()

      assert delivered[meeting.organizer_email].subject =~ "Rescheduled"
      assert delivered[meeting.attendee_email].subject =~ "Rescheduled"
    end

    test "the organiser email says the attendee moved the meeting", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(5, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      organizer = delivered_emails()[meeting.organizer_email]

      assert organizer.text_body =~ "has moved your meeting"
      refute organizer.text_body =~ "You moved this meeting"
    end

    test "the organiser email says a signed-in host moved the meeting themselves", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(5, :day))

      assert {:ok, _updated} =
               Reschedule.execute(meeting.uid, new_params, user.id, acted_by: :host)

      delivered = delivered_emails()

      assert_moved_by_host(delivered[meeting.organizer_email])
      refute delivered[meeting.attendee_email].text_body =~ "You moved this meeting"
    end

    test "still says the host moved it when the meeting's room comes later", %{
      user: user,
      meeting: meeting
    } do
      integration = insert(:video_integration, user: user, provider: "mirotalk")

      Repo.update_all(where(MeetingSchema, id: ^meeting.id),
        set: [video_integration_id: integration.id, video_room_id: nil]
      )

      new_params = reschedule_params_for(future_datetime(6, :day))

      assert {:ok, _updated} =
               Reschedule.execute(meeting.uid, new_params, user.id, acted_by: :host)

      # The room's job owns the announcement, so nothing is sent until it runs.
      refute_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})

      [job] = all_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
      expect_mirotalk_success()
      assert :ok = perform_job(VideoRoomWorker, job.args)

      assert_moved_by_host(delivered_emails()[meeting.organizer_email])
    end

    test "both emails state the slot the meeting moved away from", %{
      user: user,
      meeting: meeting
    } do
      original_start = meeting.start_time
      new_params = reschedule_params_for(future_datetime(6, :day))

      assert {:ok, updated} = Reschedule.execute(meeting.uid, new_params, user.id)
      refute DateTime.compare(updated.start_time, original_start) == :eq

      delivered = delivered_emails()

      assert delivered[meeting.attendee_email].text_body =~ "Previously scheduled for"
      assert delivered[meeting.organizer_email].text_body =~ "Previously scheduled for"
    end

    test "the attendee email carries a SEQUENCE-bumped ICS so calendars replace the old slot",
         %{user: user, meeting: meeting} do
      new_params = reschedule_params_for(future_datetime(10, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      attendee_email = delivered_emails()[meeting.attendee_email]

      assert ics = Enum.find(attendee_email.attachments, &(&1.content_type =~ "text/calendar"))
      assert ics.data =~ "SEQUENCE:1"
    end

    test "each reschedule sends a higher SEQUENCE than the one before",
         %{user: user, meeting: meeting} do
      assert {:ok, _first} =
               Reschedule.execute(
                 meeting.uid,
                 reschedule_params_for(future_datetime(10, :day)),
                 user.id
               )

      first_ics = attendee_ics(delivered_emails(), meeting)

      assert {:ok, second} =
               Reschedule.execute(
                 meeting.uid,
                 reschedule_params_for(future_datetime(12, :day)),
                 user.id
               )

      second_ics = attendee_ics(delivered_emails(), meeting)

      assert first_ics.data =~ "SEQUENCE:1"
      assert second_ics.data =~ "SEQUENCE:2"
      # Stored as the last SEQUENCE sent, so a later cancellation or a change
      # the host makes in their own calendar goes past it.
      assert second.ical_sequence == 2
      assert Repo.get!(MeetingSchema, meeting.id).ical_sequence == 2
    end

    test "dispatches the meeting.rescheduled webhook alongside the emails", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(7, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      run_channel_fanout()

      assert [%{args: %{"event_type" => "meeting.rescheduled", "meeting_id" => meeting_id}}] =
               all_enqueued(worker: WebhookWorker)

      assert meeting_id == meeting.id
    end
  end

  describe "a reschedule overtaken before its notices go out" do
    test "only the latest move is announced, with its own times", %{user: user, meeting: meeting} do
      first_target = future_datetime(10, :day)
      final_target = future_datetime(12, :day)

      assert {:ok, _first} =
               Reschedule.execute(meeting.uid, reschedule_params_for(first_target), user.id)

      assert {:ok, final} =
               Reschedule.execute(meeting.uid, reschedule_params_for(final_target), user.id)

      assert DateTime.compare(final.start_time, final_target) == :eq

      assert %{success: 1, discard: 1} = Oban.drain_queue(queue: :emails)

      # One organiser and one attendee notice, not two of each.
      emails = collect_emails()
      assert length(emails) == 2
      delivered = Map.new(emails, &{&1.to |> hd() |> elem(1), &1})

      ics = attendee_ics(delivered, meeting)
      refute ics.data =~ ics_stamp(first_target)
      assert ics.data =~ ics_stamp(final_target)
    end

    test "is dropped when the booking was cancelled meanwhile", %{user: user, meeting: meeting} do
      assert {:ok, _moved} =
               Reschedule.execute(
                 meeting.uid,
                 reschedule_params_for(future_datetime(10, :day)),
                 user.id
               )

      Repo.update_all(where(MeetingSchema, id: ^meeting.id), set: [status: :cancelled])

      assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :emails)
      refute_received {:email, _email}
    end

    test "is dropped when the booking is no longer in the status the move left it in",
         %{user: user, meeting: meeting} do
      assert {:ok, _moved} =
               Reschedule.execute(
                 meeting.uid,
                 reschedule_params_for(future_datetime(10, :day)),
                 user.id
               )

      Repo.update_all(where(MeetingSchema, id: ^meeting.id), set: [status: :awaiting_approval])

      assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :emails)
      refute_received {:email, _email}
    end

    test "is dropped when the booking awaits a new time", %{user: user, meeting: meeting} do
      assert {:ok, _moved} =
               Reschedule.execute(
                 meeting.uid,
                 reschedule_params_for(future_datetime(10, :day)),
                 user.id
               )

      Repo.update_all(where(MeetingSchema, id: ^meeting.id),
        set: [reschedule_requested_at: DateTime.utc_now()]
      )

      assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :emails)
      refute_received {:email, _email}
    end

    test "is dropped once the meeting has started", %{user: user, meeting: meeting} do
      assert {:ok, moved} =
               Reschedule.execute(
                 meeting.uid,
                 reschedule_params_for(future_datetime(10, :day)),
                 user.id
               )

      # The job still names the time the meeting stands at; only the clock
      # has passed it.
      started = DateTime.add(DateTime.utc_now(), -5, :minute)
      Repo.update_all(where(MeetingSchema, id: ^meeting.id), set: [start_time: started])

      [job] = all_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})

      Repo.update_all(where(Job, id: ^job.id),
        set: [
          args:
            Map.merge(job.args, %{
              "rescheduled_to" => DateTime.to_iso8601(started),
              "status" => moved.status
            })
        ]
      )

      assert %{success: 0, discard: 1} = Oban.drain_queue(queue: :emails)
      refute_received {:email, _email}
    end
  end

  describe "execute/4 re-arms a reminder that already fired" do
    test "schedules a fresh reminder for the new time, even though the previous reminder already completed",
         %{user: user, meeting: meeting} do
      assert :ok = Orchestrator.schedule_reminder_notifications(meeting)

      assert [%{id: reminder_job_id}] =
               all_enqueued(worker: EmailWorker, args: %{"action" => "send_reminder_emails"})

      # Simulate the reminder having already fired, as it will have for any
      # reschedule that happens after the original reminder's send time.
      {1, nil} =
        Repo.update_all(from(j in Job, where: j.id == ^reminder_job_id),
          set: [state: "completed", completed_at: DateTime.utc_now()]
        )

      new_params = reschedule_params_for(future_datetime(11, :day))
      assert {:ok, updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      assert [%{scheduled_at: new_scheduled_at, state: "scheduled"} = new_job] =
               all_enqueued(worker: EmailWorker, args: %{"action" => "send_reminder_emails"})

      refute new_job.id == reminder_job_id
      assert DateTime.compare(new_scheduled_at, updated.start_time) == :lt
    end
  end

  describe "execute/4 when the email send fails" do
    setup do
      with_scoped_config(:tymeslot, :email_service_module, RaisingEmailService)
      :ok
    end

    test "still dispatches the webhook and Telegram jobs", %{user: user, meeting: meeting} do
      new_params = reschedule_params_for(future_datetime(8, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      run_channel_fanout()

      assert [%{args: %{"event_type" => "meeting.rescheduled", "meeting_id" => meeting_id}}] =
               all_enqueued(worker: WebhookWorker)

      assert meeting_id == meeting.id

      assert [%{args: %{"event_type" => "meeting.rescheduled"}}] =
               all_enqueued(worker: TelegramWorker)
    end

    # The send now runs in the email job, not in `execute/4`, so the raise is
    # only reached there. It must fail the job, which Oban then retries, and
    # must not leave the participants' send claimed, or the retry would skip
    # it. The handler is run here directly: in the worker it runs in a linked
    # task, whose crash takes the job's process (here the test's) with it.
    test "the email job fails for a retry, leaving nothing claimed", %{
      user: user,
      meeting: meeting
    } do
      new_params = reschedule_params_for(future_datetime(8, :day))

      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      [job] = all_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})

      assert_raise KeyError, fn ->
        EmailHandlers.execute_email_action("send_reschedule_emails", job.args, job.id)
      end

      refute DeliveryClaimQueries.claimed?(job.id, "reschedule:organizer")
      refute DeliveryClaimQueries.claimed?(job.id, "reschedule:attendee")
      refute_received {:email, _email}
    end

    # Jobs queued by older code claimed the pair as one. Such a job's copies
    # went out already, so neither is sent again.
    test "a job holding the legacy participants claim sends no participant copy but tells an unclaimed guest",
         %{user: user, meeting: meeting} do
      with_scoped_config(:tymeslot, :email_service_module, Tymeslot.EmailServiceMock)
      TestMocks.setup_email_mocks()

      {:ok, [_guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])

      new_params = reschedule_params_for(future_datetime(8, :day))
      assert {:ok, _updated} = Reschedule.execute(meeting.uid, new_params, user.id)

      [job] = all_enqueued(worker: EmailWorker, args: %{"action" => "send_reschedule_emails"})

      :ok = DeliveryClaims.once(job.id, "reschedule:participants", fn -> :ok end)

      expect(Tymeslot.EmailServiceMock, :send_reschedule_email_to_organizer, 0, fn _email,
                                                                                   _details ->
        {:ok, :sent}
      end)

      expect(Tymeslot.EmailServiceMock, :send_reschedule_email_to_attendee, 0, fn _email,
                                                                                  _details ->
        {:ok, :sent}
      end)

      expect(Tymeslot.EmailServiceMock, :send_guest_reschedule, 1, fn "guest@example.com",
                                                                      _details ->
        {:ok, :sent}
      end)

      assert :ok =
               EmailHandlers.execute_email_action(
                 "send_reschedule_emails",
                 job.args,
                 job.id
               )
    end

    test "still persists the new meeting time", %{user: user, meeting: meeting} do
      target = future_datetime(9, :day)

      assert {:ok, updated} =
               Reschedule.execute(meeting.uid, reschedule_params_for(target), user.id)

      refute DateTime.compare(updated.start_time, meeting.start_time) == :eq
    end
  end

  # ----- helpers -----

  defp assert_moved_by_host(email) do
    for body <- [email.text_body, email.html_body] do
      assert body =~ "You moved this meeting."
      refute body =~ "has moved your meeting"
    end
  end

  defp attendee_ics(delivered, meeting) do
    Enum.find(
      delivered[meeting.attendee_email].attachments,
      &(&1.content_type =~ "text/calendar")
    )
  end

  # Every email delivered so far, in delivery order.
  defp collect_emails(acc \\ []) do
    receive do
      {:email, email} -> collect_emails([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp ics_stamp(%DateTime{} = utc), do: Calendar.strftime(utc, "%Y%m%dT%H%M%S")

  # The two emails a reschedule sends, keyed by recipient address, so a test
  # names the one it means instead of depending on delivery order.
  # The notices go out from an email job, so the queue is run first.
  defp delivered_emails do
    Oban.drain_queue(queue: :emails)
    assert_received {:email, first}
    assert_received {:email, second}

    Map.new([first, second], fn email ->
      {email.to |> hd() |> elem(1), email}
    end)
  end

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

  defp time_string(%DateTime{hour: hour, minute: minute}) do
    "#{pad(hour)}:#{pad(minute)}"
  end

  defp pad(number) when number < 10, do: "0#{number}"
  defp pad(number), do: Integer.to_string(number)
end
