defmodule Tymeslot.Meetings.SessionMoveTest do
  @moduledoc """
  The host moving a planned session with everyone booked on it: what is
  checked, what the move owes (the host's calendar event, the seats'
  calendar revisions, one email job per seat), the emails those jobs send,
  that a move or a new registration close whose jobs cannot all be queued
  changes nothing, and the host reschedule request a planned session no
  longer takes.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :emails

  import Mox
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Emails.Templates.AppointmentRescheduled
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.EmailVerificationJobs
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.Workers.EmailVerificationExpiryWorker
  alias Tymeslot.Notifications.EmailHandlers
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoSyncWorker

  # Each job a move owes, as a failure can strike it.
  @move_jobs [
    {"calendar update", :calendar},
    {"video room update", :video_sync},
    {"reminder", :reminder},
    {"participants' email", :seat_email},
    {"registration-closed list", :list}
  ]

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user, email: "host-session-move@example.com", name: "Host")
    insert(:profile, user: user, timezone: "Etc/UTC")
    venue = insert(:venue, user: user, name: "Main Hall")

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Introduction to X",
        duration_minutes: 90,
        is_active: true,
        max_participants: 10,
        fixed_dates: true,
        locations: [in_person_location([venue])]
      )

    {:ok, session} = PlannedSessions.add(meeting_type, user.id, at(10, ~T[18:00:00]))
    %{user: user, meeting_type: meeting_type, session: session}
  end

  defp at(days, time), do: Date.utc_today() |> Date.add(days) |> DateTime.new!(time, "Etc/UTC")

  defp seat_job_args(session, participant) do
    %{
      "action" => "send_seat_session_moved",
      "meeting_id" => session.id,
      "participant_id" => participant.id,
      "from" => DateTime.to_iso8601(session.start_time)
    }
  end

  test "moves the session and owes its calendar event and every seat an update", ctx do
    ada =
      insert(:participant, meeting: ctx.session, name: "Ada Lovelace", email: "ada@example.com")

    assert {:ok, moved} =
             PlannedSessions.move(
               ctx.session,
               ctx.user.id,
               at(12, ~T[09:30:00]),
               at(11, ~T[12:00:00])
             )

    assert moved.start_time == at(12, ~T[09:30:00])
    assert moved.end_time == at(12, ~T[11:00:00])
    assert moved.registration_closes_at == at(11, ~T[12:00:00])
    assert moved.ical_sequence == ctx.session.ical_sequence + 1
    assert Repo.reload!(ada).ical_sequence == ada.ical_sequence + 1

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => moved.id}
    )

    assert_enqueued(worker: EmailWorker, args: seat_job_args(ctx.session, ada))
  end

  # A booker paying for a seat picked the old time, so their hold is not
  # carried to the new one; a hold already settled is left as it was.
  test "releases the open seat holds and expires their checkouts", ctx do
    held = insert(:seat_hold, meeting: ctx.session, email: "paying@example.com")
    session_id = "cs_open_#{held.id}"

    insert(:booking_payment,
      meeting_id: ctx.session.id,
      seat_hold_id: held.id,
      seat_payment: true,
      seats: 1,
      host_user_id: ctx.user.id,
      provider_account_id: "acct_MOVED",
      provider_checkout_id: session_id
    )

    settled =
      insert(:seat_hold,
        meeting: ctx.session,
        email: "gone@example.com",
        status: :released,
        released_reason: :expired
      )

    Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(held.id))

    StripeStub.expect(
      :expire_checkout_session,
      StripeFixtures.object("checkout_session_expired", %{"id" => session_id})
    )

    assert {:ok, _moved} =
             PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    assert %{status: :released, released_reason: :session_moved} = SeatHolds.get(held.id)
    assert SeatHolds.get(held.id).start_time == ctx.session.start_time
    assert SeatHolds.seats_held(ctx.session.id) == 0
    assert_receive :expired

    assert [%{path: path, headers: headers}] = StripeStub.requests(:expire_checkout_session)
    assert path =~ session_id
    assert headers["stripe-account"] == "acct_MOVED"

    assert %{released_reason: :expired} = SeatHolds.get(settled.id)
  end

  test "a refused move keeps the open seat holds", ctx do
    held = insert(:seat_hold, meeting: ctx.session, email: "paying@example.com")

    assert {:error, :start_in_past} =
             PlannedSessions.move(ctx.session, ctx.user.id, at(-1, ~T[09:00:00]), nil)

    assert SeatHolds.get(held.id).status == :held
  end

  test "releases a seat awaiting verification silently, with its expiry job", ctx do
    held =
      insert(:participant,
        meeting: ctx.session,
        email: "held@example.com",
        verification_deadline_at: DateTime.add(DateTime.utc_now(:second), 30, :minute)
      )

    :ok = EmailVerificationJobs.schedule_seat_expiry(held)
    expiry = [worker: EmailVerificationExpiryWorker, args: %{"participant_id" => held.id}]
    assert_enqueued(expiry)

    {:ok, _moved} = PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    released = Repo.reload!(held)
    assert %DateTime{} = released.cancelled_at
    refute_enqueued(expiry)
    refute_enqueued(worker: EmailWorker, args: seat_job_args(ctx.session, held))
    assert {:error, :expired} = EmailVerification.verify_seat(released)
  end

  test "asks the guests to answer for the new time, but a decline stands", ctx do
    ada = insert(:participant, meeting: ctx.session, name: "Ada Lovelace")

    {:ok, [coming, not_coming]} =
      Guests.create_for_participant(ctx.session.id, ada.id, [
        "coming@example.com",
        "not.coming@example.com"
      ])

    {:ok, _accepted} = Guests.record_rsvp(coming.rsvp_token, :accepted)
    {:ok, _declined} = Guests.record_rsvp(not_coming.rsvp_token, :declined)

    {:ok, _moved} = PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    assert {:ok, %{status: :pending}} = GuestQueries.get_by_token(coming.rsvp_token)
    assert {:ok, %{status: :declined}} = GuestQueries.get_by_token(not_coming.rsvp_token)
  end

  test "refuses a start in the past, a close after the new start and a cancelled session",
       ctx do
    assert {:error, :start_in_past} =
             PlannedSessions.move(ctx.session, ctx.user.id, at(-1, ~T[09:00:00]), nil)

    assert {:error, :invalid_registration_close} =
             PlannedSessions.move(
               ctx.session,
               ctx.user.id,
               at(12, ~T[09:00:00]),
               at(13, ~T[09:00:00])
             )

    cancelled = ctx.session |> Changeset.change(status: :cancelled) |> Repo.update!()

    assert {:error, :session_started} =
             PlannedSessions.move(cancelled, ctx.user.id, at(12, ~T[09:00:00]), nil)
  end

  test "refuses a session cancelled since the host's copy of it was read", ctx do
    # Cancelled in another tab: the row is cancelled, the struct the form
    # holds still reads as a live session.
    Repo.update!(Changeset.change(ctx.session, status: :cancelled))

    assert {:error, :not_found} =
             PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    assert %{status: :cancelled, start_time: start_time} = Repo.reload!(ctx.session)
    assert start_time == at(10, ~T[18:00:00])
    refute_enqueued(worker: CalendarEventWorker, args: %{"action" => "update"})
  end

  test "refuses a time the host already has a booking at", ctx do
    {:ok, _other} = PlannedSessions.add(ctx.meeting_type, ctx.user.id, at(12, ~T[09:00:00]))

    assert {:error, _conflict} =
             PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    assert Repo.reload!(ctx.session).start_time == at(10, ~T[18:00:00])
  end

  test "the seat job emails the participant and their guests the new time", ctx do
    ada =
      insert(:participant, meeting: ctx.session, name: "Ada Lovelace", email: "ada@example.com")

    {:ok, [charles]} =
      Guests.create_for_participant(ctx.session.id, ada.id, ["charles@example.com"])

    {:ok, _invited} = GuestQueries.mark_confirmation_sent(charles, DateTime.utc_now(:second))

    {:ok, _moved} = PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    expect(Tymeslot.EmailServiceMock, :send_reschedule_email_to_attendee, fn email, details ->
      assert email == "ada@example.com"
      # The seat's own calendar entry, one revision on, so it replaces the
      # entry the participant already holds.
      assert details.uid == ParticipantSchema.calendar_uid(ada)
      assert details.ical_sequence == ada.ical_sequence + 1
      assert details.original_start_time == at(10, ~T[18:00:00])

      rendered = AppointmentRescheduled.render(:attendee, email, details)
      assert rendered.text_body =~ "has been moved"
      assert [ics] = Enum.filter(rendered.attachments, &(&1.content_type == "text/calendar"))
      assert ics.data =~ "SEQUENCE:#{ada.ical_sequence + 1}"
      {:ok, "sent"}
    end)

    expect(Tymeslot.EmailServiceMock, :send_guest_reschedule, fn email, details ->
      assert email == "charles@example.com"
      assert details.start_time == at(12, ~T[09:30:00])
      {:ok, "sent"}
    end)

    assert :ok = perform_job(EmailWorker, seat_job_args(ctx.session, ada))
  end

  test "a guest's failed copy retries the seat job without resending the participant's", ctx do
    ada =
      insert(:participant, meeting: ctx.session, name: "Ada Lovelace", email: "ada@example.com")

    {:ok, [charles]} =
      Guests.create_for_participant(ctx.session.id, ada.id, ["charles@example.com"])

    {:ok, _invited} = GuestQueries.mark_confirmation_sent(charles, DateTime.utc_now(:second))

    {:ok, _moved} = PlannedSessions.move(ctx.session, ctx.user.id, at(12, ~T[09:30:00]), nil)

    [job] =
      all_enqueued(worker: EmailWorker, args: %{"action" => "send_seat_session_moved"})

    expect(Tymeslot.EmailServiceMock, :send_reschedule_email_to_attendee, fn _email, _details ->
      {:ok, "sent"}
    end)

    expect(Tymeslot.EmailServiceMock, :send_guest_reschedule, 2, fn "charles@example.com",
                                                                    _details ->
      case Process.get(:guest_attempts, 0) do
        0 ->
          Process.put(:guest_attempts, 1)
          {:error, :smtp_unavailable}

        _retry ->
          {:ok, "sent"}
      end
    end)

    assert {:error, {:guest_emails_failed, 1}} =
             EmailHandlers.execute_email_action("send_seat_session_moved", job.args, job.id)

    # The retry sends the guest's copy only; the participant's is not repeated.
    assert :ok = EmailHandlers.execute_email_action("send_seat_session_moved", job.args, job.id)
  end

  test "the seat job sends nothing to someone who has left", ctx do
    ada =
      insert(:participant,
        meeting: ctx.session,
        name: "Ada Lovelace",
        cancelled_at: DateTime.utc_now(:second)
      )

    # The email service mock has no expectation: any send would fail the test.
    assert {:discard, _reason} = perform_job(EmailWorker, seat_job_args(ctx.session, ada))
  end

  for {job, kind} <- @move_jobs do
    test "a move whose #{job} cannot be queued changes nothing, and moving again makes it once",
         ctx do
      session = ctx.session |> Changeset.change(video_room_id: "room-1") |> Repo.update!()
      ada = insert(:participant, meeting: session, name: "Ada Lovelace")
      held = insert(:seat_hold, meeting: session, email: "paying@example.com")
      new_start = at(12, ~T[09:30:00])
      new_close = at(11, ~T[12:00:00])
      queued = queued_jobs()

      reminders = reminder_jobs()
      assert reminders != []
      assert [_list] = list_jobs()

      LogCapture.attach(scope: :test)

      JobRefusal.with_refused_inserts(refusal(unquote(kind)), :queue_not_available, fn ->
        assert {:error, _reason} =
                 PlannedSessions.move(session, ctx.user.id, new_start, new_close)
      end)

      assert %{meta: %{meeting_id: logged_id, reason: reason}} =
               LogCapture.await_log("Failed to move the planned session")

      assert logged_id == session.id
      assert reason =~ "queue_not_available"

      unmoved = Repo.reload!(session)
      assert unmoved.start_time == session.start_time
      assert unmoved.registration_closes_at == session.registration_closes_at
      assert unmoved.ical_sequence == session.ical_sequence
      assert Repo.reload!(ada).ical_sequence == ada.ical_sequence
      assert SeatHolds.get(held.id).status == :held
      assert queued_jobs() == queued

      assert {:ok, moved} = PlannedSessions.move(session, ctx.user.id, new_start, new_close)

      assert moved.start_time == new_start
      assert %{status: :released, released_reason: :session_moved} = SeatHolds.get(held.id)

      assert [_update] =
               all_enqueued(worker: CalendarEventWorker, args: %{"action" => "update"})

      assert [_room] = all_enqueued(worker: VideoSyncWorker, args: %{"action" => "update"})
      assert [_email] = all_enqueued(worker: EmailWorker, args: seat_job_args(session, ada))

      assert Enum.map(reminder_jobs(), & &1.args["start_time"]) ==
               Enum.map(reminders, fn _reminder -> DateTime.to_iso8601(new_start) end)

      assert [list] = list_jobs()
      assert DateTime.compare(list.scheduled_at, new_close) == :eq
    end
  end

  test "a registration close whose participant list cannot be moved with it stays as it was",
       ctx do
    new_close = at(9, ~T[12:00:00])
    queued = queued_jobs()
    assert [_list] = list_jobs()

    JobRefusal.with_refused_inserts(refusal(:list), :queue_not_available, fn ->
      assert {:error, :queue_not_available} =
               PlannedSessions.set_registration_close(ctx.session, ctx.user.id, new_close)
    end)

    assert Repo.reload!(ctx.session).registration_closes_at == nil
    assert queued_jobs() == queued

    assert {:ok, updated} =
             PlannedSessions.set_registration_close(ctx.session, ctx.user.id, new_close)

    assert updated.registration_closes_at == new_close
    assert [list] = list_jobs()
    assert DateTime.compare(list.scheduled_at, new_close) == :eq
  end

  defp refusal(:calendar), do: JobRefusal.worker(CalendarEventWorker)
  defp refusal(:video_sync), do: JobRefusal.worker(VideoSyncWorker)
  defp refusal(:reminder), do: JobRefusal.action("send_reminder_emails")
  defp refusal(:seat_email), do: JobRefusal.action("send_seat_session_moved")
  defp refusal(:list), do: JobRefusal.action("send_registration_closed")

  defp reminder_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_reminder_emails"})

  defp list_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_registration_closed"})

  # Every job waiting, as it stands: a refused change adds, removes and
  # re-times none.
  defp queued_jobs do
    all_enqueued()
    |> Enum.map(&{&1.id, &1.args, &1.scheduled_at})
    |> Enum.sort()
  end

  test "a planned session takes no host reschedule request", ctx do
    assert Policy.can_request_reschedule?(ctx.session) == {:error, {:not_reschedulable, :planned}}
  end
end
