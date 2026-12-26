defmodule Tymeslot.Bookings.RescheduleSeat do
  @moduledoc """
  Move-my-seat: reschedules a single participant of a group meeting to a new
  slot of the same meeting type, in one transaction.

  The participant is booked as a fresh seat at the new slot via
  `GroupScheduling.book_seat/3`, carrying over their personal data, answers,
  and guest emails; the old seat is cancelled from inside that same
  transaction through the `:on_booked` callback, so the move is atomic
  without nesting a transaction of our own around it. (Nesting it was worse
  than redundant: `Repo.rollback/1` unwinds to the outermost transaction, so
  `book_seat/3` never saw its own rollback and its retry of the first-booker
  race could not run.) A new management token is generated (the token column
  is unique and the cancelled row keeps the old one); the confirmation email
  delivers the new links.

  On `{:error, :slot_full}` (or `:time_conflict`, the target clashing with
  another of the organiser's meetings) the
  transaction rolls back, the old seat stands, and `{:error, :slot_taken}`
  is returned so the booking UI's existing bounce-back UX fires unchanged.

  The old seat is cancelled under the old meeting's row lock with a fresh
  liveness re-check, the way `Tymeslot.Bookings.CancelSeat` cancels one: of a
  move and a cancellation of the same seat racing each other, exactly one
  succeeds. A move that loses fails with `{:error, :already_cancelled}` and
  takes no seat at the new slot.

  The move is checked like any other booking of the new time: the
  organiser's connected calendar is re-read (ignoring the group meeting the
  seat joins, whose event already holds the time), and a move that creates a
  new slot is subject to the host's conflict check and booking limits inside
  `Scheduling`'s transaction. A move onto an existing slot adds no meeting
  row and so is not limit-checked. The seat keeps the old meeting's
  duration, type and organiser; the booking page it was submitted from must
  belong to that organiser.

  One date of a package is refused with `{:error, :part_of_package}`: only
  its host moves it, with everyone on it (`Tymeslot.Meetings.SessionMove`).

  ## A move off the old meeting's last seat

  When the mover is the old meeting's only live seat, the old meeting is
  cancelled inside the move transaction (`SeatRelease.cancel_if_emptied/1`,
  under the row lock the move already holds), and its time is therefore
  not a conflict for the move: a lone participant can shift their seat by
  half an hour within their own hour. Both the calendar re-read and the
  conflict check leave the old meeting out in that case, and only then.
  While other seats remain on it, the old meeting goes ahead at its old time
  and still occupies the host, so a new slot overlapping it is refused like
  any other clash. A seat still awaiting its booker's email verification is
  one of those: the old meeting is then held for verification again rather
  than cancelled, and a held slot occupies its time as any slot does. Cancelling it in the same transaction is what makes
  leaving it out safe: committed separately, a booker could join the old
  meeting between the move and its cancellation, and the host would hold
  two overlapping meetings.
  """

  require Logger

  alias Tymeslot.Auth
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.Bookings.BookerGuests
  alias Tymeslot.Bookings.CalendarCheck
  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Bookings.RefusalLog
  alias Tymeslot.Bookings.SeatEffects
  alias Tymeslot.Bookings.SeatRelease
  alias Tymeslot.Bookings.SlotActivation
  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.Bookings.Validation
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.PackageSeat
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.Attribution
  alias Tymeslot.Meetings.GroupMeetingQueries
  alias Tymeslot.Meetings.GroupScheduling
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatLookup
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Notifications.Events.Seats

  @typedoc "New-slot parameters, same shape as `Bookings.Reschedule`."
  @type reschedule_params :: %{
          required(:date) => String.t(),
          required(:time) => String.t(),
          required(:duration) => integer() | String.t(),
          required(:user_timezone) => String.t(),
          optional(:shown_end) => DateTime.t() | nil
        }

  @spec execute(String.t(), reschedule_params(), integer() | nil) ::
          {:ok, %{meeting: struct(), participant: struct(), created_meeting?: boolean()}}
          | {:error, term()}
  def execute(management_token, new_params, organizer_user_id)
      when is_binary(management_token) do
    with {:ok, participant} <- ParticipantQueries.get_by_token(management_token),
         :ok <- ensure_live(participant),
         {:ok, old_meeting} <- MeetingQueries.get_meeting(participant.meeting_id),
         :ok <- ensure_same_organizer(old_meeting, organizer_user_id),
         :ok <- PackageSeat.check_separate(participant),
         :ok <- check_movable(old_meeting) do
      meeting_type = resolve_meeting_type(old_meeting)
      # A series seat may move as far as the series reaches, past the window.
      config =
        old_meeting.organizer_user_id
        |> Schedules.booking_config(meeting_type)
        |> BookingSeries.widen_window(participant)

      with :ok <- ensure_group_type(meeting_type),
           {:ok, new_times} <- new_times(new_params, old_meeting, meeting_type, config),
           :ok <- ensure_time_changes(old_meeting, new_times) do
        move_to_target(old_meeting, participant, new_times, meeting_type, config)
      end
    else
      {:error, :not_found} -> {:error, :meeting_not_found}
      error -> error
    end
  end

  @doc """
  The meeting a move of the seat behind `management_token` would cancel
  with it: the seat's meeting when the seat is its only live one and the
  meeting is `organizer_user_id`'s, otherwise `nil`.

  The seat-move booking page leaves this meeting out of the host's busy
  times and booking-limit counts, as the submit does (see "A move off the
  old meeting's last seat" above), so it offers exactly the times the move
  can take: a lone participant sees their own hour as free, while a seat
  sharing its meeting with others sees it busy. An unlocked read, for
  display only; the submit decides again under the old meeting's row lock.

  Takes the token, or the live seat a page has already loaded for it
  (`Tymeslot.Meetings.fetch_live_seat/1`), whose liveness and count are
  then read again here.
  """
  @spec vacated_meeting(String.t() | SeatLookup.seat() | nil, integer() | nil) ::
          struct() | nil
  def vacated_meeting(management_token, organizer_user_id)
      when is_binary(management_token) and is_integer(organizer_user_id) do
    case Meetings.fetch_live_seat(management_token) do
      {:ok, seat} -> vacated_meeting(seat, organizer_user_id)
      {:error, _dead_end} -> nil
    end
  end

  def vacated_meeting(%{participant: participant, meeting: meeting}, organizer_user_id)
      when is_integer(organizer_user_id) do
    with :ok <- ensure_same_organizer(meeting, organizer_user_id),
         true <- last_live_seat?(meeting, participant) do
      meeting
    else
      _not_vacated -> nil
    end
  end

  def vacated_meeting(_seat, _organizer_user_id), do: nil

  defp check_movable(old_meeting) do
    old_meeting
    |> Policy.can_reschedule_meeting?()
    |> RefusalLog.log(old_meeting, "Seat move blocked by policy")
  end

  # A seat awaiting its booker's email verification is refused as if its
  # token named no seat, as `SeatLookup.fetch_live_seat/1` refuses it: the
  # held booker's only way on is the verification link. A seat is never
  # held again once verified or cancelled, so the check needs no lock.
  defp ensure_live(%{cancelled_at: nil} = participant) do
    if ParticipantSchema.unverified?(participant), do: {:error, :not_found}, else: :ok
  end

  defp ensure_live(_participant), do: {:error, :already_cancelled}

  # The seat link only says which seat to move; the page it was submitted
  # from says whose calendar the new time was picked from. A seat moved from
  # another organiser's page (a hand-edited URL) would be checked against
  # that organiser's schedule while landing on this one's, so it is refused
  # as if the seat did not exist there.
  defp ensure_same_organizer(%{organizer_user_id: id}, id) when is_integer(id),
    do: ensure_host_active(id)

  defp ensure_same_organizer(_old_meeting, _organizer_user_id), do: {:error, :meeting_not_found}

  # A booking page opened before its host asked to delete their account can
  # still submit; the host's meetings are about to go, so the seat is unknown.
  defp ensure_host_active(user_id) do
    if Auth.deletion_pending?(user_id), do: {:error, :meeting_not_found}, else: :ok
  end

  defp guest_emails(participant) do
    participant.id
    |> GuestQueries.list_for_participant()
    |> Enum.map(& &1.email)
  end

  # The seats the move takes with it: the booker's and all their guests'.
  defp seats(participant, guest_emails),
    do: BookerGuests.people(%{emails: guest_emails, unnamed: participant.unnamed_guests})

  defp ensure_group_type(meeting_type) do
    if movable_type?(meeting_type), do: :ok, else: {:error, :seat_not_movable}
  end

  @doc """
  Whether a seat on a meeting of `meeting_type` (resolved as the move
  resolves it, `nil` for a deleted type) can be moved at all.

  A type that is no longer a group type (its limit turned back to one)
  takes no seat moves: its existing group meetings keep their seats but
  accept nobody new, and a fresh slot would be a one-seat meeting with no
  attendee. A deleted type (`nil`) takes none either: a slot created by the
  move would be a group meeting belonging to no type, which no booking page
  offers and no type update keeps in step. The seat-move page asks this up
  front, so it can say so instead of offering times the move would refuse.
  """
  @spec movable_type?(map() | nil) :: boolean()
  def movable_type?(nil), do: false
  def movable_type?(meeting_type), do: MeetingTypeSchema.group?(meeting_type)

  # The participant's own slot is offered on the page like any other with a
  # spot free, and picking it moves nothing: their seat would only collide
  # with itself. Said as what it is rather than as a slot already booked.
  defp ensure_time_changes(old_meeting, new_times) do
    if DateTime.compare(old_meeting.start_time, new_times.start_time) == :eq,
      do: {:error, :seat_time_unchanged},
      else: :ok
  end

  # The meeting type a rescheduled seat is checked and, if it creates a new
  # slot, built against: the same one the offered grid came from. `nil` when
  # the meeting carries no type or the type has since been deleted, which
  # `ensure_group_type/1` refuses.
  defp resolve_meeting_type(%{meeting_type_id: nil}), do: nil

  defp resolve_meeting_type(old_meeting),
    do: MeetingTypes.get_meeting_type(old_meeting.meeting_type_id, old_meeting.organizer_user_id)

  # The same re-read of the organiser's connected calendar that a booking
  # (`Create`) and a whole-meeting reschedule (`Reschedule`) make, through the
  # same module, so a time the host has since blocked elsewhere cannot be
  # moved onto. When the move joins a live group slot, that meeting's own
  # event is excluded, exactly as `Create` excludes it for a joining seat.
  # The old meeting's event is excluded only when the mover is its last seat
  # (see the module doc); with other seats on it, it keeps its time whatever
  # this seat does. That read is unlocked: should someone join the old
  # meeting meanwhile, the conflict check inside the seat transaction
  # re-decides under the lock and counts the old meeting after all. A clash
  # collapses to `:slot_taken`; an unreadable busy set stays
  # `:availability_unverifiable`.
  defp verify_calendar_free(old_meeting, participant, new_times, config, guest_emails) do
    slot = %{
      organizer_user_id: old_meeting.organizer_user_id,
      start_datetime: new_times.start_time,
      end_datetime: new_times.end_time
    }

    join_target =
      GroupScheduling.join_target(
        old_meeting.meeting_type_id,
        new_times.start_time,
        seats(participant, guest_emails)
      )

    vacated = if last_live_seat?(old_meeting, participant), do: old_meeting

    case CalendarCheck.enforce(slot, config, exclude: [join_target, vacated]) do
      :ok -> :ok
      {:error, :availability_unverifiable} = unverifiable -> unverifiable
      {:error, _reason} -> {:error, :slot_taken}
    end
  end

  # A fixed-date type's seat moves only onto another of its planned sessions
  # (`Tymeslot.Meetings.PlannedSessions`), so the new time is not checked
  # against the schedule: only its start is read here. `check_target/5`
  # decides whether a session is there to take it, and gives the times that
  # session has, whose length need not be the old one's. The seat is held to
  # the end its booker was shown (`:shown_end`).
  defp new_times(params, old_meeting, meeting_type, config) do
    if FixedDates.sessions?(meeting_type) do
      with {:ok, {start_time, end_time}} <-
             Validation.parse_meeting_times(
               params.date,
               params.time,
               old_meeting.duration,
               params.user_timezone
             ) do
        {:ok,
         %{
           start_time: start_time,
           end_time: end_time,
           duration_minutes: old_meeting.duration,
           shown_end: Map.get(params, :shown_end)
         }}
      end
    else
      Validation.prepare_new_times(params, old_meeting, meeting_type, config)
    end
  end

  defp move_to_target(old_meeting, participant, new_times, meeting_type, config) do
    guest_emails = guest_emails(participant)
    booked_against = {meeting_type, config}

    with {:ok, new_times} <-
           check_target(old_meeting, participant, guest_emails, new_times, booked_against),
         do: move_seat(old_meeting, participant, new_times, meeting_type, guest_emails)
  end

  # The target of a fixed-date move is one of the type's planned sessions,
  # open for registration with room for the seat and its guests. The host's
  # calendar plays no part: the session is already the host's own. The
  # registration close is read unlocked here and again under the row lock
  # by `GroupScheduling.book_seat/3`, which refuses a session that closed in
  # between as `:slot_full`, bounced as `:slot_taken`.
  #
  # Returns the times the seat moves to: the session's own, or `new_times`
  # for any other type.
  defp check_target(old_meeting, participant, guest_emails, new_times, {meeting_type, config}) do
    if FixedDates.sessions?(meeting_type) do
      case GroupScheduling.join_target(
             old_meeting.meeting_type_id,
             new_times.start_time,
             seats(participant, guest_emails)
           ) do
        %{planned: true} = session ->
          if PlannedSessions.open?(session),
            do: {:ok, Map.merge(new_times, session_times(session))},
            else: {:error, :slot_taken}

        _no_open_session ->
          {:error, :slot_taken}
      end
    else
      with :ok <-
             verify_calendar_free(old_meeting, participant, new_times, config, guest_emails),
           do: {:ok, new_times}
    end
  end

  defp session_times(session) do
    %{
      start_time: session.start_time,
      end_time: session.end_time,
      duration_minutes: session.duration
    }
  end

  # The live target meeting's own snapshotted capacity governs when the move
  # joins an existing slot (`SeatWrites.take_seat/5` reads it
  # directly); the type's `max_participants` only seeds the capacity of a
  # brand-new slot, where the current limit is authoritative rather than the
  # old meeting's capacity.
  defp move_seat(old_meeting, participant, new_times, meeting_type, guest_emails) do
    %{max_participants: max_participants} = meeting_type

    old_meeting
    |> SeatEffects.rebuilt_slot_attrs(new_times, participant)
    |> GroupScheduling.book_seat(seat_request(participant, guest_emails, max_participants),
      also_lock: old_meeting.id,
      exclude_from_conflicts: fn ->
        if last_live_seat?(old_meeting, participant), do: old_meeting.uid
      end,
      on_booked: fn booking -> settle_move(booking, old_meeting, participant) end,
      join_only: FixedDates.sessions?(meeting_type),
      shown_end: Map.get(new_times, :shown_end)
    )
    |> handle_move(old_meeting, participant)
  end

  # Whether the mover is the old meeting's only seat, held seats counted, so
  # the move cancels the old meeting with it. Asked inside the seat
  # transaction under the old meeting's row lock (`:also_lock`), where nobody
  # can join or leave the old meeting before the move commits, so the old
  # meeting is left out of the conflict check only when `vacate_old_seat/2`
  # does cancel it: beside a held seat it is held again, still on its time.
  # A planned session is never vacated: it stays when its last participant
  # moves away (`SeatRelease.cancel_if_emptied/1`), as does a meeting with
  # a seat held for a booker still paying.
  defp last_live_seat?(%{planned: true}, _participant), do: false

  defp last_live_seat?(old_meeting, participant) do
    ParticipantQueries.count_live_held_for_meeting(old_meeting.id) == 1 and
      SeatHolds.seats_held(old_meeting.id) == 0 and
      match?({:ok, %{cancelled_at: nil}}, ParticipantQueries.get(participant.id))
  end

  # Runs inside the seat transaction: vacates the old seat, brings a held
  # target slot to life, and moves the seat's payment, if it has one, to the
  # new seat (no price difference is charged or refunded). The outcome
  # reaches `after_commit/3` as the booking's `:on_booked_result`.
  defp settle_move(booking, old_meeting, participant) do
    with {:ok, vacated} <- vacate_old_seat(old_meeting, participant),
         {:ok, slot} <- activate_if_held(booking) do
      :ok =
        MeetingPayments.move_seat_payment(participant.id, booking.participant, booking.meeting)

      {:ok, %{vacated: vacated, slot: slot}}
    end
  end

  # A slot held for email verification (its only seats are still held) is
  # joinable, and the mover's seat, confirmed already, is its first to count.
  # The slot was read under its row lock by `book_seat/3`, in this
  # transaction, so its status is authoritative here: `SlotActivation`
  # confirms it and schedules what a slot coming to life owes (the calendar
  # event's creation, reminders, the video room). It sends no confirmation:
  # the mover moved rather than booked, and `after_commit/3` sends their
  # reschedule emails, which tell the organiser of the slot too. Returns the
  # confirmed slot, or `nil` when the slot was live or this move created it.
  defp activate_if_held(%{
         created_meeting?: false,
         meeting: %MeetingSchema{status: :awaiting_verification} = slot,
         participant: seat
       }) do
    with {:ok, _no_fan_out} <-
           SlotActivation.activate_seat_in_transaction(slot, seat, emails: false) do
      MeetingQueries.get_meeting(slot.id)
    end
  end

  # A slot awaiting payment the move confirmed reports `created_meeting?:
  # true`, as one the move created does, and gets its jobs after commit like
  # any new slot. One its organiser was told was cancelled is announced as
  # going ahead after all here, with the move, as a held slot is above.
  defp activate_if_held(%{created_meeting?: true, meeting: slot, participant: seat}) do
    with :ok <- SlotActivation.announce_revival(slot, seat, emails: false), do: {:ok, nil}
  end

  defp activate_if_held(_booking), do: {:ok, nil}

  # Cancels the old seat, then the old meeting if that seat was its last. A
  # failure to cancel an emptied old meeting rolls the whole move back: its
  # time may already have been treated as free.
  defp vacate_old_seat(old_meeting, participant) do
    with {:ok, _cancelled_seat} <- cancel_old_seat(old_meeting, participant) do
      SeatRelease.cancel_if_emptied(old_meeting)
    end
  end

  # Runs inside the seat transaction, after the new seat is taken. The old
  # meeting's row lock (already held, see `book_seat/3`'s `:also_lock`) is
  # the one `CancelSeat` takes, so the seat's liveness is re-read under it:
  # a cancellation of this seat that committed first makes the move fail and
  # roll the new seat back, rather than both succeeding.
  defp cancel_old_seat(old_meeting, participant) do
    with %{status: status} when status != :cancelled <-
           GroupMeetingQueries.lock_for_update(old_meeting.id),
         {:ok, %{cancelled_at: nil} = current} <- ParticipantQueries.get(participant.id) do
      ParticipantQueries.cancel_moved(current)
    else
      _gone -> {:error, :already_cancelled}
    end
  end

  defp handle_move({:ok, booked}, old_meeting, participant) do
    Telemetry.booking_rescheduled(:booker)
    after_commit(old_meeting, participant, booked)
  end

  defp handle_move({:error, reason}, old_meeting, participant)
       when reason in [:slot_full, :time_conflict],
       do: log_and_bounce(old_meeting, participant, reason, :slot_taken)

  defp handle_move({:error, :already_cancelled}, old_meeting, participant) do
    Logger.info("Seat cancelled by a concurrent request before it could move",
      meeting_id: old_meeting.id,
      participant_id: participant.id
    )

    {:error, :already_cancelled}
  end

  defp handle_move({:error, :booking_limit_reached}, _old_meeting, _participant),
    do: {:error, :booking_limit_reached}

  # The mover already holds a live seat (`:already_booked`) or a checkout
  # still open (`:seat_held`) at the target slot, found under the lock before
  # the insert; the index catches the rest below. Or the type became a
  # package since the seat was booked, and the target is one of its dates, or
  # the host gave the target another length than the page showed.
  defp handle_move({:error, reason}, old_meeting, participant)
       when reason in [:already_booked, :seat_held, :package_only, :session_length_changed],
       do: log_and_bounce(old_meeting, participant, reason, reason)

  defp handle_move({:error, %Ecto.Changeset{} = changeset}, old_meeting, participant) do
    cond do
      # The first-booker race exhausted book_seat/3's retry: the target slot
      # was created by someone else in the meantime, which is the same story
      # for the mover as a full slot.
      MeetingSchema.unique_slot_violation?(changeset) ->
        log_and_bounce(old_meeting, participant, changeset, :slot_taken)

      # The mover already holds a live seat at the target slot (most likely a
      # second tab), which trips the same unique index `CreateGroup` maps to
      # `:already_booked` — that has user-facing copy already; the generic
      # "failed to update" does not.
      ParticipantSchema.duplicate_seat?(changeset) ->
        log_and_bounce(old_meeting, participant, changeset, :already_booked)

      true ->
        log_and_bounce(old_meeting, participant, changeset, :failed_to_update_meeting)
    end
  end

  defp handle_move({:error, reason}, old_meeting, participant),
    do: log_and_bounce(old_meeting, participant, reason, :failed_to_update_meeting)

  defp log_and_bounce(old_meeting, participant, reason, error) do
    Logger.error("Failed to reschedule seat",
      meeting_id: old_meeting.id,
      participant_id: participant.id,
      reason: LogFormat.reason(reason)
    )

    {:error, error}
  end

  # Matches Section B's seat_request() contract:
  # %{participant: map, guest_emails: [String.t()], max_participants: pos_integer}
  # A series' seat stays in its series, at its place, when it moves: the new
  # row is the same occurrence, so the series still confirms it and a room
  # job releasing held seat confirmations still leaves it out. Its
  # attribution and the time it was booked come along too, as the move is no
  # new booking (`ParticipantSchema.move_away_changeset/2`).
  defp seat_request(participant, guest_emails, max_participants) do
    %{
      participant:
        Map.merge(Attribution.take(participant), %{
          name: participant.name,
          email: participant.email,
          phone: participant.phone,
          company: participant.company,
          message: participant.message,
          timezone: participant.timezone,
          locale: participant.locale,
          custom_field_answers: participant.custom_field_answers,
          unnamed_guests: participant.unnamed_guests,
          series_id: participant.series_id,
          series_position: participant.series_position,
          booked_at: participant.booked_at || participant.inserted_at
        }),
      guest_emails: guest_emails,
      max_participants: max_participants
    }
  end

  # A held slot the move brought to life had its jobs scheduled with the
  # move (`activate_if_held/1`); it is announced like any other slot here.
  defp after_commit(
         old_meeting,
         old_participant,
         %{on_booked_result: %{slot: %{} = slot}} = booked
       ) do
    booked = %{booked | meeting: slot}
    finish_move(old_meeting, old_participant, booked)
  end

  defp after_commit(old_meeting, old_participant, booked) do
    SeatEffects.schedule_calendar_job(booked.meeting, booked.created_meeting?)

    # A move never defers its own notification to the video-room worker —
    # unlike a fresh booking's first seat, the mover already gets their
    # reschedule email (with the old event's cancel attachment) right here;
    # holding it back for a room that may take a while would leave them
    # without the one email confirming the old slot is gone. The room is
    # still worth having ready, quietly, for whoever opens the new event.
    if booked.created_meeting?, do: SeatEffects.schedule_new_slot_effects(booked.meeting)

    finish_move(old_meeting, old_participant, booked)
  end

  defp finish_move(old_meeting, old_participant, booked) do
    # Both slots belong to the same meeting type, so one broadcast covers
    # the freed seat and the taken seat alike; the cache holds availability
    # per organiser, and both slots are theirs.
    SeatEffects.broadcast_and_invalidate(old_meeting)

    old_slot = finish_old_meeting(old_meeting, booked.on_booked_result.vacated)

    Seats.seat_rescheduled(booked.meeting, booked.participant, old_meeting, old_participant,
      old_slot: old_slot
    )

    {:ok, booked}
  end

  # If the move emptied the old meeting, it was cancelled with the move, or
  # held for verification again beside held seats, and that is finished here
  # (calendar event deleted). The returned
  # `t:Tymeslot.Meetings.Seats.slot_outcome/0` is what the organiser's one
  # email about the move then says of the old slot: empty and free, or
  # cancelled while held seats keep its time. Otherwise the old event is
  # refreshed so its attendee list drops the mover.
  defp finish_old_meeting(_old_meeting, {:cancelled, cancelled_meeting}) do
    Cancel.finalise_cancellation(cancelled_meeting)
    :freed
  end

  defp finish_old_meeting(_old_meeting, {:held, confirmed_meeting}) do
    SeatRelease.finish_return_to_held(confirmed_meeting)
    :held
  end

  # Another leaver held the old slot first: the organiser was told then that
  # its meeting is off, so the move's email adds nothing about it, and a held
  # slot has no calendar event to refresh.
  defp finish_old_meeting(_old_meeting, :already_held), do: :goes_ahead

  defp finish_old_meeting(old_meeting, :seats_remain) do
    CalendarJobs.schedule_job(old_meeting, "update")
    :goes_ahead
  end
end
