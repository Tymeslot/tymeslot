defmodule Tymeslot.Meetings.SeatHoldConversion do
  @moduledoc """
  Converting a paid seat hold into a participant: the locks, the refusals
  decided before any write, and the seat taken through
  `Tymeslot.Meetings.SeatWrites`. Called through
  `Tymeslot.Meetings.GroupScheduling.convert_hold/2`.

  A hold of a paid package converts with its holds on every other date, or
  not at all (`convert_package/2`).
  """

  alias Tymeslot.BookingSeries.SeriesQueries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.ContentTranslations.AttendeeTexts
  alias Tymeslot.MeetingPayments.PaymentTiming
  alias Tymeslot.Meetings.GroupMeetingQueries
  alias Tymeslot.Meetings.MeetingConflictQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.PackageHoldQueries
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.SeatHoldQueries
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Meetings.SeatWrites
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias Tymeslot.Repo

  @typedoc """
  The seat a hold became. For a package, its first date's, with the
  `:series` and the `:bookings` of every date.
  """
  @type converted :: %{
          required(:meeting) => Meeting.t(),
          required(:participant) => ParticipantSchema.t(),
          required(:created_meeting?) => boolean(),
          required(:on_booked_result) => term(),
          optional(:series) => SeriesSchema.t(),
          optional(:bookings) => [map()]
        }

  @doc """
  Converts the seat hold `hold_id` into a participant once its payment has
  completed, booking its booker and their guests as `book_seat/3` would.

  Runs inside the caller's transaction (the payment webhook's, which holds
  the payment row) and takes the locks in the order every writer of a hold
  takes them: the organiser's schedule lock, the hold's meeting row, then
  the hold. The meeting is found by the hold's `meeting_id`, never by the
  slot the hold snapshotted.

    * A hold still held, or released on its expiry or a failure, converts
      while a slot has room for all its seats: its own meeting while that
      still holds its slot, else the live meeting at that meeting's slot,
      else a new one (`:new_slot`).
    * A hold still held on its own meeting reserved its seats before any
      registration close, so it converts there even once a planned
      session's registration has closed. A hold released already reserves
      nothing and respects the close like any other booking. Decided by the
      hold's state, never its `expires_at`: a delayed webhook or a sweeper
      replay can arrive after the expiry for a payment made inside it.
    * A hold already converted, released because its meeting was cancelled
      or its planned session moved, or whose meeting its host has since
      cancelled is refused as `:hold_not_convertible`; its payment is always
      refunded. A hold released by a move snapshotted a time its session no
      longer has, so it never falls back to another meeting at that slot. A
      meeting cancelled because its last participant left is no host's decision:
      the hold converts onto its slot as a hold whose meeting lapsed does.
    * A hold of one date whose type has since become a package
      (`PackageDates.check_single_seat/1`) is refused as
      `:hold_not_convertible`.
    * A hold whose meeting has started (`PaymentTiming.too_late?/1`), live or
      lapsed, is refused as `:already_started`; for a package, any date's.
    * No room for the hold's seats, a closed registration it did not
      reserve against, or no meeting to join on a type that takes no new
      one, is refused as `:slot_full`.

  Refusals are decided under the locks before anything is written and
  come back as `{:refused, reason}`, leaving the caller's transaction
  usable. Every `{:error, reason}` has rolled the caller's transaction back
  (a refusal met only once writing, `:slot_full`, `:already_booked` or
  `:seat_held` among them, or a unique-slot violation, which a confirmed
  meeting of the organiser's at the slot raises and which has aborted it in
  Postgres), so
  the caller must settle the payment in a fresh transaction.

  The hold stops counting against its slot before the seats are taken, so a
  slot it alone fills still takes it. Joining an `:awaiting_payment` meeting
  confirms it and reports `created_meeting?: true`, as for a free seat.

  A hold of a package, whichever date it is for, converts them all under the
  schedule lock, the series row, then every date's meeting and every hold in
  date order. Each hold is judged as above before any is written, so one
  refused leaves nothing converted. A package whose holds had lapsed must
  also still be the one that was paid for, its dates neither moved, added to
  nor taken away, or it is refused as `:hold_not_convertible`; its series,
  closed when they lapsed, is open again once they convert. The booking
  returned is the first date's, with the `:series` and the `:bookings` of
  every date. A hold whose series is gone cannot be told from one date of a
  package sold on its own, so it is refused as `:hold_not_convertible` too.

  Options:
    * `:on_booked`: as for `book_seat/3`, run with the booking once the
      participant exists; for a package, once per date.
    * `:new_slot` (required): `(hold, meeting -> {:ok, (-> meeting_attrs),
      max_participants} | :none)`, asked only when the hold's own meeting no
      longer holds its slot: the capacity of a meeting the conversion would
      create there and a function building its attrs (called only if it is
      created), or `:none` for a type that takes no new meeting (a
      fixed-date type, whose sessions only its host plans).
  """
  @spec convert_hold(Ecto.UUID.t(), keyword()) ::
          {:ok, converted()}
          | {:refused, :slot_full | :already_started | :hold_not_convertible}
          | {:error, term()}
  def convert_hold(hold_id, opts) when is_binary(hold_id) do
    hooks = %{
      on_booked: Keyword.get(opts, :on_booked, fn _booking -> {:ok, :noop} end),
      new_slot: Keyword.fetch!(opts, :new_slot),
      join_only: false,
      hold: nil,
      registration_reserved?: false,
      exclude_from_conflicts: fn -> nil end
    }

    case Repo.transaction(fn -> hold_id |> SeatHoldQueries.get() |> convert(hooks) end) do
      {:ok, {:refused, _reason} = refused} -> refused
      {:ok, booking} -> {:ok, booking}
      {:error, _reason} = error -> error
    end
  end

  # The hold is read unlocked first only to find the organiser whose
  # schedule lock comes before its meeting's row lock, and whether it is one
  # of a package's.
  defp convert(%SeatHoldSchema{series_position: nil} = unlocked, hooks),
    do: convert_single(unlocked, hooks)

  defp convert(%SeatHoldSchema{series_id: series_id}, hooks) when is_binary(series_id),
    do: convert_package(series_id, hooks)

  defp convert(_gone_or_without_its_series, _hooks), do: {:refused, :hold_not_convertible}

  defp convert_package(series_id, hooks) do
    with {:ok, %SeriesSchema{organizer_user_id: organizer_id}} when is_integer(organizer_id) <-
           SeriesQueries.get(series_id),
         :ok = MeetingConflictQueries.lock_organizer_schedule(organizer_id),
         %SeriesSchema{} = series <- SeriesQueries.lock(series_id) do
      # Its dates are planned sessions, so a date gone is never made again.
      hooks = %{hooks | new_slot: fn _hold, _date -> :none end}

      dates =
        for hold <- PackageHoldQueries.list(series_id),
            do: GroupMeetingQueries.lock_for_update(hold.meeting_id)

      holds = PackageHoldQueries.lock(series_id)

      with :ok <- complete(series, holds),
           {:ok, seats} <- package_targets(holds, dates, hooks),
           :ok <- as_paid_for(series, holds) do
        convert_all(series, seats, hooks)
      end
    else
      _gone -> {:refused, :hold_not_convertible}
    end
  end

  defp complete(%SeriesSchema{occurrences_count: count}, holds) do
    if Enum.map(holds, & &1.series_position) == Enum.to_list(1..count),
      do: :ok,
      else: {:refused, :hold_not_convertible}
  end

  # Every date is on a meeting of its own, so converting one never changes
  # what was decided for another.
  defp package_targets(holds, dates, hooks) do
    result =
      holds
      |> Enum.zip(dates)
      |> Enum.reduce_while([], fn {hold, own}, seats ->
        with :ok <- convertible(hold, own),
             {:ok, target} <- conversion_target(hold, own, hooks) do
          {:cont, [{target, hold, own} | seats]}
        else
          {:refused, _reason} = refused -> {:halt, refused}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: result
  end

  # Holds still held keep the host from changing the dates
  # (`PackageDates.booked?/2`), and a move releases them. Lapsed ones keep
  # nothing, so the dates paid for must be the package's still.
  defp as_paid_for(series, holds) do
    if Enum.all?(holds, &(&1.status == :held)) or same_dates?(series, holds),
      do: :ok,
      else: {:refused, :hold_not_convertible}
  end

  defp same_dates?(%SeriesSchema{meeting_type_id: nil}, _holds), do: false

  defp same_dates?(series, holds) do
    type = MeetingTypes.get_meeting_type(series.meeting_type_id, series.organizer_user_id)

    SeriesSettings.package?(type) and
      Enum.map(PackageDates.sessions(type), &{&1.id, &1.start_time}) ==
        Enum.map(holds, &{&1.meeting_id, &1.start_time})
  end

  defp convert_all(series, seats, hooks) do
    {:ok, series} = SeriesQueries.reopen(series)

    [first | _rest] =
      bookings =
      Enum.map(seats, fn {target, hold, own} -> convert_into(target, hold, own, hooks) end)

    Map.merge(first, %{
      series: series,
      bookings: bookings,
      on_booked_result: Enum.flat_map(bookings, &List.wrap(&1.on_booked_result))
    })
  end

  defp convert_single(%SeatHoldSchema{id: hold_id} = unlocked, hooks) do
    case MeetingQueries.get_meeting(unlocked.meeting_id) do
      {:ok, %Meeting{organizer_user_id: organizer_id}} when is_integer(organizer_id) ->
        :ok = MeetingConflictQueries.lock_organizer_schedule(organizer_id)
        own = GroupMeetingQueries.lock_for_update(unlocked.meeting_id)
        hold = SeatHoldQueries.get_for_update(hold_id)

        with :ok <- convertible(hold, own),
             :ok <- sold_singly(own),
             {:ok, target} <- conversion_target(hold, own, hooks) do
          convert_into(target, hold, own, hooks)
        end

      _gone ->
        {:refused, :hold_not_convertible}
    end
  end

  # The type may have become a package once the hold had lapsed.
  defp sold_singly(own) do
    with {:error, :package_only} <- PackageDates.check_single_seat(own),
         do: {:refused, :hold_not_convertible}
  end

  defp convertible(%SeatHoldSchema{status: :converted}, _own),
    do: {:refused, :hold_not_convertible}

  defp convertible(%SeatHoldSchema{released_reason: reason}, _own)
       when reason in [:meeting_cancelled, :session_moved],
       do: {:refused, :hold_not_convertible}

  defp convertible(%SeatHoldSchema{} = hold, %Meeting{status: :cancelled} = own) do
    if cancelled_by_host?(own, hold), do: {:refused, :hold_not_convertible}, else: :ok
  end

  defp convertible(%SeatHoldSchema{}, %Meeting{}), do: :ok
  defp convertible(_hold, _own), do: {:refused, :hold_not_convertible}

  # A meeting cancelled because it emptied (`Tymeslot.Bookings.SeatRelease`)
  # has no live participant and had no open hold when it was cancelled, so
  # this hold had lapsed already. A cancellation by its host (or its
  # calendar) leaves its participants on it, and releases its open holds as
  # `:meeting_cancelled`, one of which a meeting without participants must
  # have had, or it would have emptied already; a planned session never
  # empties.
  defp cancelled_by_host?(%Meeting{planned: true}, _hold), do: true
  defp cancelled_by_host?(_own, %SeatHoldSchema{status: :held}), do: true

  defp cancelled_by_host?(%Meeting{id: meeting_id}, _hold),
    do:
      ParticipantQueries.count_live_for_meeting(meeting_id) > 0 or
        SeatHoldQueries.released_for_meeting?(meeting_id, :meeting_cancelled)

  # Decided by the rule `SeatWrites.take_seat/5` applies once the hold has
  # stopped counting, so a slot found joinable here is joined without a
  # rollback.
  defp conversion_target(hold, own, hooks) do
    cond do
      PaymentTiming.too_late?(own) -> {:refused, :already_started}
      slot_live?(own) -> join_target_for(own, hold)
      true -> fallback_target(hold, own, hooks)
    end
  end

  # The hold's own meeting no longer holds its slot: the live meeting there
  # now, or a new one.
  defp fallback_target(hold, own, hooks) do
    case hooks.new_slot.(hold, own) do
      {:ok, build_attrs, max_participants} ->
        # A second meeting row, locked after the hold. Safe: every path
        # that locks two meetings takes the organiser's schedule lock
        # first (held here), and a writer locking a single meeting never
        # waits on a second one while holding it.
        case GroupMeetingQueries.get_live_for_update(own.meeting_type_id, own.start_time) do
          nil -> create_target_for(build_attrs, max_participants, hold)
          %Meeting{} = live -> join_target_for(live, hold)
        end

      :none ->
        {:refused, :slot_full}
    end
  end

  defp join_target_for(meeting, hold) do
    reserved = own_held_seats(meeting, hold)
    seats_left = meeting.capacity - Seats.seats_occupied(meeting.id) + reserved

    if SeatWrites.joinable?(meeting, hold.seats, seats_left) and
         (reserved > 0 or SeatWrites.registration_open?(meeting)),
       do: {:ok, {:join, meeting, reserved > 0}},
       else: {:refused, :slot_full}
  end

  defp create_target_for(build_attrs, max_participants, hold) do
    if max_participants >= 2 and hold.seats <= max_participants,
      do: {:ok, {:create, build_attrs, max_participants}},
      else: {:refused, :slot_full}
  end

  defp own_held_seats(
         %Meeting{id: meeting_id},
         %SeatHoldSchema{status: :held, meeting_id: meeting_id} = hold
       ),
       do: hold.seats

  defp own_held_seats(_meeting, _hold), do: 0

  defp slot_live?(meeting),
    do: meeting.status in MeetingState.occupying() and not MeetingState.slot_void?(meeting)

  defp convert_into(target, hold, own, hooks) do
    :ok = SeatHoldQueries.mark_converted(hold.id)

    {live_meeting, meeting_attrs, max_participants, hooks} =
      case target do
        {:join, meeting, reserved?} ->
          {meeting, booker_texts(own, hold), meeting.capacity,
           %{hooks | registration_reserved?: reserved?}}

        {:create, build_attrs, max_participants} ->
          {nil, build_attrs.(), max_participants, hooks}
      end

    seat_request = %{
      participant:
        hold
        |> SeatWrites.hold_snapshot()
        # Booked when they went to pay, as a paid one-to-one meeting is, and
        # not whenever the payment came through.
        |> Map.merge(%{
          unnamed_guests: SeatHoldSchema.unnamed_guests(hold),
          booked_at: hold.inserted_at
        }),
      guest_emails: Enum.map(hold.guests, & &1["email"]),
      max_participants: max_participants
    }

    booking = SeatWrites.take_seat(live_meeting, meeting_attrs, seat_request, hold.seats, hooks)
    :ok = SeatHoldQueries.link_participant(hold.id, booking.participant.id)
    SeatWrites.run_on_booked(booking, hooks.on_booked)
  end

  # The booker read the slot in their own language on the hold's own
  # meeting, so their locale's copy of its texts comes with them to the
  # meeting they join (`AttendeeTexts.merge/2`); joining the own meeting
  # again adds nothing.
  defp booker_texts(own, hold) do
    own
    |> Map.take(AttendeeTexts.keys())
    |> Map.put(:attendee_texts, Map.take(own.attendee_texts || %{}, [hold.locale]))
  end
end
