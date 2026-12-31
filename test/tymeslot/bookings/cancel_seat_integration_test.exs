defmodule Tymeslot.Bookings.CancelSeatIntegrationTest do
  @moduledoc """
  Integration coverage for participant seat cancellation: seat freed and
  broadcast, calendar event updated, emails sent; last leaver cancels the
  whole meeting and deletes the calendar event.

  Delivery is asserted through `Tymeslot.EmailServiceMock` (Mox) rather than
  `Swoosh.TestAssertions` — see `Tymeslot.Bookings.GroupBookingEmailsIntegrationTest`
  for the rationale: `Tymeslot.Emails.Delivery.deliver/1` runs every send
  inside the `Tymeslot.Infrastructure.CircuitBreaker` GenServer, so the
  `{:email, ...}` message Swoosh's test adapter posts never reaches the
  test process. Mocking at the `Config.email_service_module/0` boundary
  still drives the full cancel -> job -> handler flow end to end.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag sync: :telemetry

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [open_schedule_for: 1]
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Phoenix.PubSub
  alias Tymeslot.Availability.Cache
  alias Tymeslot.Bookings.{Cancel, CancelSeat, Create}
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.ChannelFanoutWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user, email: "organizer@example.com", name: "Test Organizer")
    profile = insert(:profile, user: user, timezone: "America/New_York")
    open_schedule_for(profile)

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        is_active: true,
        max_participants: 3
      )

    meeting_params = %{
      date: Date.add(Date.utc_today(), 2),
      time: "14:00",
      duration: "30min",
      user_timezone: "America/New_York",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id
    }

    {:ok, meeting} =
      Create.execute(meeting_params, %{"name" => "Leaver", "email" => "leaver@example.com"})

    {:ok, _meeting} =
      Create.execute(meeting_params, %{"name" => "Stayer", "email" => "stayer@example.com"})

    participants = ParticipantQueries.list_live_for_meeting(meeting.id)
    leaver = Enum.find(participants, &(&1.email == "leaver@example.com"))
    stayer = Enum.find(participants, &(&1.email == "stayer@example.com"))

    %{meeting_type: meeting_type, meeting: meeting, leaver: leaver, stayer: stayer}
  end

  test "cancelling a seat frees it, broadcasts, updates the calendar event, and emails both sides",
       %{meeting_type: meeting_type, meeting: meeting, leaver: leaver} do
    :ok = PubSub.subscribe(Tymeslot.PubSub, "group_seats:#{meeting_type.id}")

    seats_before = Seats.seats_left(meeting, meeting_type.max_participants)

    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)

    reloaded = Repo.get!(MeetingSchema, meeting.id)
    assert reloaded.status == :confirmed
    assert Seats.seats_left(reloaded, meeting_type.max_participants) == seats_before + 1

    assert_receive {:seat_update, _meeting_type_id}

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => meeting.id}
    )

    expect(EmailServiceMock, :send_cancellation_email_to_attendee, fn attendee_email, details ->
      assert attendee_email == "leaver@example.com"
      assert details.attendee_name == "Leaver"
      assert String.contains?(details.cancel_url, leaver.management_token)
      # Worded as the participant's own act, with the meeting going ahead.
      assert details.seat_given_up == true
      assert details.slot_freed == false
      {:ok, "sent"}
    end)

    # The organiser is told who left and that the meeting carries on, never
    # with the leaver's seat links.
    expect(EmailServiceMock, :send_seat_update_to_organizer, fn :cancelled,
                                                                organizer_email,
                                                                details ->
      assert organizer_email == "organizer@example.com"
      assert details.attendee_name == "Leaver"
      assert details.attendee_email == "leaver@example.com"
      assert details.seats_taken == 1
      refute inspect(details) =~ leaver.management_token
      {:ok, "sent"}
    end)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_seat_cancellation_emails",
               "meeting_id" => meeting.id,
               "participant_id" => leaver.id,
               "slot_freed" => false
             })
  end

  test "the last leaver cancels the whole meeting and deletes the calendar event",
       %{meeting: meeting, leaver: leaver, stayer: stayer} do
    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)
    assert {:ok, :meeting_cancelled} = CancelSeat.execute(stayer.management_token)

    reloaded = Repo.get!(MeetingSchema, meeting.id)
    assert reloaded.status == :cancelled

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "delete", "meeting_id" => meeting.id}
    )
  end

  # A seat and what giving it up owes commit together: the seat's own emails,
  # the host's channels, and the event's refresh or, for the last seat, its
  # deletion.
  for {job, worker} <- [
        {"calendar job", CalendarEventWorker},
        {"emails", EmailWorker},
        {"channel announcement", ChannelFanoutWorker}
      ] do
    test "a seat whose #{job} cannot be queued is not given up, nor its meeting cancelled",
         %{meeting: meeting, leaver: leaver, stayer: stayer} do
      before = all_enqueued()

      assert {:error, :unavailable} =
               refusing(unquote(worker), fn -> CancelSeat.execute(leaver.management_token) end)

      assert Repo.reload!(leaver).cancelled_at == nil
      assert all_enqueued() == before

      assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)
      before_last = all_enqueued()

      assert {:error, :unavailable} =
               refusing(unquote(worker), fn -> CancelSeat.execute(stayer.management_token) end)

      assert Repo.reload!(stayer).cancelled_at == nil
      assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
      assert all_enqueued() == before_last

      assert {:ok, :meeting_cancelled} = CancelSeat.execute(stayer.management_token)
      assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_seat_cancellation_emails", "participant_id" => stayer.id}
      )
    end
  end

  defp refusing(worker, fun),
    do: JobRefusal.with_refused_inserts(JobRefusal.worker(worker), :unavailable, fun)

  test "each seat given up counts as one cancelled booking, the last one too",
       %{leaver: leaver, stayer: stayer} do
    ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])

    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)
    assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, %{by: :booker}}

    # The last seat takes the meeting with it: one booking ends, not two.
    assert {:ok, :meeting_cancelled} = CancelSeat.execute(stayer.management_token)
    assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, %{by: :booker}}
    refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
  end

  test "a refused seat cancellation is not counted", %{leaver: leaver} do
    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)
    ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])

    assert {:error, :already_cancelled} = CancelSeat.execute(leaver.management_token)

    refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
  end

  test "a cancelled seat cannot be cancelled twice", %{leaver: leaver} do
    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)
    assert {:error, :already_cancelled} = CancelSeat.execute(leaver.management_token)
  end

  # A freed seat changes what the booking page may offer, and availability is
  # cached per organiser. Without the invalidation the slot kept reading as
  # full (or stayed hidden entirely, for the last leaver) until the cache
  # aged out, however loudly the seat broadcast said otherwise.
  test "cancelling a seat drops the organiser's cached availability",
       %{meeting: meeting, leaver: leaver} do
    cache_key =
      Cache.availability_range_key(
        meeting.organizer_user_id,
        Date.utc_today(),
        Date.add(Date.utc_today(), 41),
        "Etc/UTC",
        30,
        nil,
        nil
      )

    Cache.put(cache_key, {:ok, %{"seeded" => true}})

    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)

    assert Cache.get_or_compute(cache_key, fn -> :recomputed end) == :recomputed
  end

  # Whoever asks second must see the other's work. Without a row lock both
  # leavers count the other as still live, so neither cancels the meeting and
  # a confirmed slot survives with nobody on it — still holding the
  # organiser's calendar and still firing reminders.
  test "two people leaving one after the other still cancel the meeting",
       %{meeting: meeting, leaver: leaver, stayer: stayer} do
    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)
    assert {:ok, :meeting_cancelled} = CancelSeat.execute(stayer.management_token)

    assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled
    assert ParticipantQueries.count_live_for_meeting(meeting.id) == 0
  end

  # The public meeting-level cancel link resolves the meeting by its uid and
  # calls this same function with no opts (see
  # `Tymeslot.Bookings.Cancel.validate_cancellation/2`). It must not be able
  # to cancel a live group meeting out from under everyone else on it.
  test "the public path refuses to cancel a live group meeting", %{meeting: meeting} do
    assert {:error, :group_meeting_not_cancellable} = Cancel.execute(meeting)
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  # The guard above distinguishes the two paths by an explicit `:caller` opt,
  # which means every real entry point has to thread it correctly. These two
  # pin the production context functions rather than `Cancel.execute/2`
  # directly, so a caller that forgets the opt is caught here and not in
  # production: the host's dashboard cancel must still work on a group
  # meeting, and the participant-facing link must still be refused.
  test "the host's dashboard cancel-with-refund still cancels a group meeting",
       %{meeting: meeting} do
    assert {:ok, cancelled} =
             Meetings.cancel_meeting_with_refund(meeting, meeting.organizer_user_id, :none)

    assert cancelled.status == :cancelled
    assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled
  end

  test "the participant-facing cancel link is refused for a group meeting",
       %{meeting: meeting} do
    assert {:error, :group_meeting_not_cancellable} = Meetings.cancel_meeting(meeting)
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  test "organiser cancel-all emails every live participant and voids guest RSVPs",
       %{meeting: meeting, leaver: leaver, stayer: stayer} do
    {:ok, [guest]} =
      Guests.create_for_participant(meeting.id, stayer.id, ["stayers.guest@example.com"])

    {:ok, guest} = GuestQueries.mark_confirmation_sent(guest, DateTime.utc_now(:second))
    assert {:ok, _accepted} = Meetings.record_guest_rsvp(guest.rsvp_token, :accepted)

    assert {:ok, cancelled_meeting} = Cancel.execute(meeting, caller: :organizer)
    assert cancelled_meeting.status == :cancelled

    # Regression coverage for the enqueue path itself, not just the handler:
    # a group meeting has no meeting-row attendee, and the notification
    # layer used to reject it before ever calling `schedule_cancellation_emails/1`.
    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_cancellation_emails",
        "meeting_id" => meeting.id
      }
    )

    expect(EmailServiceMock, :send_cancellation_email_to_organizer, fn organizer_email, details ->
      assert organizer_email == "organizer@example.com"
      # The two bookers and the guest one of them brings.
      assert details.attendee_name == "3 participants"
      {:ok, "sent"}
    end)

    # The guest is told on their own participant's calendar entry.
    expect(EmailServiceMock, :send_guest_cancellation, fn email, details ->
      assert email == "stayers.guest@example.com"
      assert details.uid == stayer.id
      assert details.attendee_name == "Stayer"
      {:ok, "sent"}
    end)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_cancellation_emails",
               "meeting_id" => meeting.id
             })

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_seat_meeting_cancellation",
        "meeting_id" => meeting.id,
        "participant_id" => leaver.id
      }
    )

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_seat_meeting_cancellation",
        "meeting_id" => meeting.id,
        "participant_id" => stayer.id
      }
    )

    expect(EmailServiceMock, :send_cancellation_email_to_attendee, fn attendee_email, details ->
      assert attendee_email == "leaver@example.com"
      assert details.attendee_name == "Leaver"
      {:ok, "sent"}
    end)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_seat_meeting_cancellation",
               "meeting_id" => meeting.id,
               "participant_id" => leaver.id
             })

    expect(EmailServiceMock, :send_cancellation_email_to_attendee, fn attendee_email, details ->
      assert attendee_email == "stayer@example.com"
      assert details.attendee_name == "Stayer"
      {:ok, "sent"}
    end)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_seat_meeting_cancellation",
               "meeting_id" => meeting.id,
               "participant_id" => stayer.id
             })

    # The guest's RSVP link, live a moment ago, is inert on a cancelled meeting.
    assert {:error, :meeting_closed} = Meetings.record_guest_rsvp(guest.rsvp_token, :declined)
  end

  # A participant's guests are guests of their seat: when the seat goes,
  # the meeting-level cancellation never reaches them (the seat is no longer
  # live), so the seat's own cancellation must.
  test "a cancelled seat's invited guests are sent a cancellation of that seat's calendar entry",
       %{meeting: meeting, leaver: leaver} do
    {:ok, [invited, declined, _never_invited]} =
      Guests.create_for_participant(meeting.id, leaver.id, [
        "invited@example.com",
        "declined@example.com",
        "never@example.com"
      ])

    for guest <- [invited, declined] do
      {:ok, _guest} = GuestQueries.mark_confirmation_sent(guest, DateTime.utc_now(:second))
    end

    assert {:ok, _declined} = Meetings.record_guest_rsvp(declined.rsvp_token, :declined)

    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)

    test_pid = self()

    stub(EmailServiceMock, :send_cancellation_email_to_attendee, fn _email, _details ->
      {:ok, "sent"}
    end)

    stub(EmailServiceMock, :send_seat_update_to_organizer, fn _variant, _email, _details ->
      {:ok, "sent"}
    end)

    stub(EmailServiceMock, :send_guest_cancellation, fn email, details ->
      send(test_pid, {:guest_cancellation, email, details})
      {:ok, "sent"}
    end)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_seat_cancellation_emails",
               "meeting_id" => meeting.id,
               "participant_id" => leaver.id,
               "slot_freed" => false
             })

    assert_received {:guest_cancellation, "invited@example.com", details}
    assert_received {:guest_cancellation, "declined@example.com", _details}
    refute_received {:guest_cancellation, "never@example.com", _details}

    # The leaver's seat, stamped one revision above its invitation.
    assert details.uid == leaver.id
    assert details.ical_sequence == 0
    assert details.attendee_name == "Leaver"
    refute Map.has_key?(details, :attendee_email)
  end

  # A guest missed in a mail outage is told on the retry, and only they are:
  # every leg of the job is claimed on it.
  test "a seat cancellation retries the guest a mail outage missed, and only them",
       %{meeting: meeting, leaver: leaver} do
    {:ok, guests} =
      Guests.create_for_participant(meeting.id, leaver.id, [
        "reached@example.com",
        "missed@example.com"
      ])

    for guest <- guests do
      {:ok, _guest} = GuestQueries.mark_confirmation_sent(guest, DateTime.utc_now(:second))
    end

    assert {:ok, :seat_cancelled} = CancelSeat.execute(leaver.management_token)

    expect(EmailServiceMock, :send_cancellation_email_to_attendee, 1, fn _email, _details ->
      {:ok, "sent"}
    end)

    expect(EmailServiceMock, :send_seat_update_to_organizer, 1, fn :cancelled, _email, _d ->
      {:ok, "sent"}
    end)

    test_pid = self()
    failed = :atomics.new(1, [])

    stub(EmailServiceMock, :send_guest_cancellation, fn email, _details ->
      send(test_pid, {:guest_send, email})

      if email == "missed@example.com" and :atomics.compare_exchange(failed, 1, 0, 1) == :ok,
        do: {:error, :smtp_down},
        else: {:ok, "sent"}
    end)

    [job] =
      all_enqueued(worker: EmailWorker, args: %{"action" => "send_seat_cancellation_emails"})

    assert {:snooze, _seconds} = EmailWorker.perform(%{job | attempt: job.attempt + 1})
    assert_received {:guest_send, "reached@example.com"}
    assert_received {:guest_send, "missed@example.com"}

    assert :ok = EmailWorker.perform(%{job | attempt: job.attempt + 2})
    assert_received {:guest_send, "missed@example.com"}
    refute_received {:guest_send, _email}
  end

  # The host cancelling the whole meeting between the seat's pre-transaction
  # read and its row lock has already told every participant the meeting is
  # off; the seat cancellation must not go on to cancel the seat and send its
  # own emails on top. The organiser's cancellation is committed right after
  # `CancelSeat` reads the meeting, before it takes the lock.
  test "a seat cancelled while the host cancels the meeting is refused as meeting cancelled",
       %{meeting: meeting, leaver: leaver} do
    handler_id = "cancel-seat-race-#{inspect(make_ref())}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:tymeslot, :repo, :query],
      fn _event, _measurements, %{source: source}, _config ->
        if source == "meetings" and self() == test_pid do
          :telemetry.detach(handler_id)

          MeetingSchema
          |> Repo.get!(meeting.id)
          |> Changeset.change(status: :cancelled)
          |> Repo.update!()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:error, :meeting_cancelled} = CancelSeat.execute(leaver.management_token)

    assert {:ok, %{cancelled_at: nil}} = ParticipantQueries.get(leaver.id)

    refute_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_seat_cancellation_emails", "participant_id" => leaver.id}
    )
  end

  # The cancellation policy checks in `CancelSeat.execute/1` all run before
  # the transaction, off reads taken without a lock. Two concurrent cancels of
  # the same seat can both pass those checks off the same stale, still-live
  # read before either commits. Without a re-check under the meeting lock, the
  # loser blindly re-cancels an already-cancelled participant and re-runs the
  # last-leaver side effects, scheduling a calendar "update" job that would
  # resurrect the event the winner just deleted, and re-notifying the organiser
  # of a meeting that is already gone.
  test "a concurrent double-cancel of the last seat does not resurrect the calendar event",
       %{meeting_type: meeting_type, meeting: %{organizer_user_id: organizer_user_id}} do
    {solo_meeting, participant} = book_solo_seat(meeting_type, organizer_user_id)

    results =
      1..2
      |> Enum.map(fn _attempt ->
        Task.async(fn -> CancelSeat.execute(participant.management_token) end)
      end)
      |> Task.await_many(5_000)

    # Which refusal the loser gets depends on where the winner's commit lands.
    # Between its read of the seat and its read of the meeting, it sees a live
    # seat on a cancelled meeting; before or after both, a cancelled seat.
    assert [{:error, refusal}, {:ok, :meeting_cancelled}] = Enum.sort(results)
    assert refusal in [:already_cancelled, :meeting_cancelled]

    assert_cancelled_and_event_only_deleted(solo_meeting)
  end

  # The loser of two cancels that has read both the seat and the meeting before
  # the winner commits: only the seat's re-read under the lock keeps the
  # cancelled meeting from answering as though the organiser had cancelled it.
  # The winner is committed right after the loser reads the meeting.
  test "a second cancel that read the seat still live is refused as already cancelled",
       %{meeting_type: meeting_type, meeting: %{organizer_user_id: organizer_user_id}} do
    {solo_meeting, participant} = book_solo_seat(meeting_type, organizer_user_id)
    test_pid = self()
    Process.put(:winner_due, true)

    TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event,
                                                                     _measurements,
                                                                     query ->
      if query.source == "meetings" && Process.delete(:winner_due) do
        send(test_pid, {:winner, CancelSeat.execute(participant.management_token)})
      end
    end)

    assert {:error, :already_cancelled} = CancelSeat.execute(participant.management_token)
    assert_received {:winner, {:ok, :meeting_cancelled}}

    assert_cancelled_and_event_only_deleted(solo_meeting)
  end

  # A meeting with a single live participant from the start, so the only
  # calendar job a cancel of its seat could legitimately produce is a
  # "delete": no earlier seat cancellation has queued an "update" of its own.
  defp book_solo_seat(meeting_type, organizer_user_id) do
    params = %{
      date: Date.add(Date.utc_today(), 9),
      time: "14:00",
      duration: "30min",
      user_timezone: "America/New_York",
      organizer_user_id: organizer_user_id,
      meeting_type_id: meeting_type.id
    }

    assert {:ok, meeting} =
             Create.execute(params, %{"name" => "Solo Leaver", "email" => "solo@example.com"})

    assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)

    {meeting, participant}
  end

  defp assert_cancelled_and_event_only_deleted(meeting) do
    assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "delete", "meeting_id" => meeting.id}
    )

    refute_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => meeting.id}
    )
  end
end
