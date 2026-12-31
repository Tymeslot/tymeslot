defmodule Tymeslot.Meetings.PlannedSessions do
  @moduledoc """
  The sessions a host plans on a fixed-date group meeting type
  (`Tymeslot.MeetingTypes.FixedDates`).

  A session is the type's group meeting row itself, created by the host
  before anyone has signed up and flagged `planned`. Everything a group
  slot already does then applies to it unchanged: bookers join it as
  participants (`Tymeslot.Meetings.GroupScheduling` finds the live row by
  type and start time), its calendar event is kept in step with them, its
  reminders and video room are its own, and the host cancels it like any
  other group meeting, telling everyone booked on it.

  Every function that changes a session takes the acting user's id and
  refuses with `{:error, :not_found}` a type or session that user does not
  own, so a caller that read the struct carelessly cannot act on another
  host's plan.

  What is different is that the session exists because it was planned, not
  because somebody booked it:

    * it is on the host's calendar from the moment it is planned;
    * it stays when its last participant leaves
      (`Tymeslot.Bookings.SeatRelease`);
    * it is offered until registration closes, at `registration_closes_at`
      or, without one, at its start (`open?/2`), rather than by the type's
      availability schedule;
    * the host moves it or changes its length from the meeting type, with
      everyone on it (`move/5`), rather than asking each participant to book
      again;
    * when registration closes, the host is emailed who signed up
      (`Tymeslot.Notifications.Email.PlannedSessionEmails`).
  """

  require Logger

  alias Ecto.UUID
  alias Tymeslot.Bookings.{BuildParams, CalendarJobs, MeetingAttributes, SeatEffects}
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.PackageRefunds
  alias Tymeslot.Meetings.Cancellation
  alias Tymeslot.Meetings.GroupMeetingQueries
  alias Tymeslot.Meetings.MeetingConflictQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.Scheduling
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Meetings.SessionMove
  alias Tymeslot.Meetings.Telemetry
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias Tymeslot.Repo

  @type add_error ::
          :not_fixed_dates
          | :start_in_past
          | :invalid_registration_close
          | :invalid_duration
          | :time_conflict
          | PackageDates.add_refusal()
          | {:validation_error, Ecto.Changeset.t()}
          | term()

  @doc "The type's live planned sessions, in start order, past ones included."
  @spec list(map()) :: [Meeting.t()]
  def list(%{id: meeting_type_id}), do: GroupMeetingQueries.list_planned_for_type(meeting_type_id)

  @doc "The type's live planned sessions that have not started yet, in start order."
  @spec upcoming(map(), DateTime.t()) :: [Meeting.t()]
  def upcoming(%{id: meeting_type_id}, now \\ Clock.utc_now()),
    do: GroupMeetingQueries.list_planned_for_type(meeting_type_id, now)

  @doc """
  `list/1` for each of `meeting_types` in one query, keyed by type id; a
  type without sessions maps to `[]`.
  """
  @spec list_by_type([map()]) :: %{integer() => [Meeting.t()]}
  def list_by_type(meeting_types), do: by_type(meeting_types, nil)

  @doc "`upcoming/2` for each of `meeting_types` in one query, keyed by type id."
  @spec upcoming_by_type([map()], DateTime.t()) :: %{integer() => [Meeting.t()]}
  def upcoming_by_type(meeting_types, now \\ Clock.utc_now()), do: by_type(meeting_types, now)

  @doc """
  `meeting_types` with the lengths of the dates each fixed-date group type
  still has to come on it (`:planned_lengths`, in minutes, shortest first),
  which a listing shows rather than the type's own: each date may have one of
  its own. A package shows its number of dates instead
  (`PackageDates.put_counts/1`). One query, and none without such a type.
  """
  @spec put_lengths([map()]) :: [map()]
  def put_lengths(meeting_types) do
    case Enum.filter(meeting_types, &dated_singly?/1) do
      [] ->
        meeting_types

      dated ->
        sessions_by_type = upcoming_by_type(dated)

        Enum.map(meeting_types, fn type ->
          case Map.get(sessions_by_type, type.id, []) do
            [] -> type
            sessions -> %{type | planned_lengths: lengths(sessions)}
          end
        end)
    end
  end

  defp dated_singly?(type), do: FixedDates.sessions?(type) and not SeriesSettings.package?(type)

  defp lengths(sessions) do
    sessions
    |> Enum.map(&DateTime.diff(&1.end_time, &1.start_time, :minute))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp by_type(meeting_types, from) do
    ids = Enum.map(meeting_types, & &1.id)

    grouped =
      ids
      |> GroupMeetingQueries.list_planned_for_types(from)
      |> Enum.group_by(& &1.meeting_type_id)

    Map.new(ids, &{&1, Map.get(grouped, &1, [])})
  end

  @doc "How many people are booked on `session`: its live participants, not their guests."
  @spec participant_count(Meeting.t()) :: non_neg_integer()
  def participant_count(%Meeting{id: id}), do: ParticipantQueries.count_live_for_meeting(id)

  @doc """
  How many people are booked on `sessions` of `meeting_type`. Someone on two
  dates booked one by one counts for each, as they are told of each; a
  package's bookers are on every date still to come, so each counts once.
  """
  @spec booker_count(map(), [Meeting.t()]) :: non_neg_integer()
  def booker_count(meeting_type, sessions) do
    counts =
      sessions
      |> Enum.map(& &1.id)
      |> Seats.counts_by_meeting()
      |> Enum.map(fn {_id, %{participants: participants}} -> participants end)

    if SeriesSettings.package?(meeting_type),
      do: Enum.max(counts, fn -> 0 end),
      else: Enum.sum(counts)
  end

  @doc """
  The paid seats that cancelling `sessions` refunds in full (`cancel/3`):
  how many payments, and each currency's total
  (`BookingPayments.seat_money_summary/1`). A package booked on them counts
  once, for the share of its dates still to come
  (`PackageRefunds.withdrawal_shares/1`). A seat paid outside the refund
  window is left out: the cancellation leaves it to the host's Stripe
  dashboard, and its email to the host says so.
  """
  @spec seat_refunds([Meeting.t()]) :: BookingPayments.outstanding_refunds_summary()
  def seat_refunds(sessions) when is_list(sessions) do
    seats =
      Enum.flat_map(
        sessions,
        &BookingPayments.seat_payments_for_meeting(&1.id, &1.organizer_user_id)
      )

    {refundable, _outside_window} =
      BookingPayments.split_by_refund_window(seats ++ package_shares(sessions))

    BookingPayments.seat_money_summary(refundable)
  end

  defp package_shares([]), do: []

  defp package_shares([%Meeting{organizer_user_id: host_id} | _rest] = sessions) do
    sessions
    |> Enum.map(& &1.id)
    |> PackageRefunds.booked_on(host_id)
    |> PackageRefunds.withdrawal_shares()
  end

  @doc """
  When registration for `session` closes: its `registration_closes_at`, or
  its start when it has none.
  """
  @spec registration_closes_at(Meeting.t()) :: DateTime.t()
  def registration_closes_at(%Meeting{registration_closes_at: %DateTime{} = closes_at}),
    do: closes_at

  def registration_closes_at(%Meeting{start_time: start_time}), do: start_time

  @doc "Whether people can still sign up for `session` at `now`."
  @spec open?(Meeting.t(), DateTime.t()) :: boolean()
  def open?(%Meeting{planned: true} = session, now \\ Clock.utc_now()) do
    DateTime.compare(now, registration_closes_at(session)) == :lt
  end

  @doc """
  Those of `sessions` people can still sign up for at `now`, in the order
  given, each with its seats left: open for registration (`open?/2`) with at
  least one seat free. The seats of all of them are counted together.
  """
  @spec bookable([Meeting.t()], DateTime.t()) :: [{Meeting.t(), pos_integer()}]
  def bookable(sessions, now) do
    open = Enum.filter(sessions, &open?(&1, now))
    seats_left = Seats.seats_left_by_meeting(open)

    for session <- open, left = seats_left[session.id], left > 0, do: {session, left}
  end

  @doc """
  Plans a session of `meeting_type`, which `user_id` must own, starting at
  `starts_at` (UTC) and holding its participant limit.

  Both options may be left out. `:registration_closes_at` must lie in the
  future and not after the start. `:duration_minutes` is how long this
  session lasts, by default the type's own duration; any length a meeting
  type may have will do, else `{:error, :invalid_duration}`. The session
  must not overlap another of the host's Tymeslot bookings, but the host's
  booking limits do not apply: they meter bookings people make, and this is
  the host's own plan.

  A package takes no date once one has started or someone is booked, nor
  more than a series may have (`PackageDates.check_can_add/2`). That is
  decided for the type as it is then stored, whatever `meeting_type` says,
  under the organiser's schedule lock and in the transaction that stores the
  session, so no booking can land in between.

  Its calendar event, reminders and video room are scheduled with it, exactly
  as for a slot a first booking created, and a one-off
  event archived once its sessions were over is back with it, the calendar it
  books into blocking again (`Tymeslot.MeetingTypes.OneOffEvents.reopen/1`).
  """
  @spec add(map(), integer(), DateTime.t(), keyword()) ::
          {:ok, Meeting.t()} | {:error, :not_found | add_error()}
  def add(meeting_type, user_id, starts_at, opts \\ [])

  def add(%{user_id: user_id} = meeting_type, user_id, %DateTime{} = starts_at, opts) do
    now = Keyword.get(opts, :now, Clock.utc_now())
    starts_at = DateTime.truncate(starts_at, :second)

    closes_at =
      case Keyword.get(opts, :registration_closes_at) do
        %DateTime{} = closes_at -> DateTime.truncate(closes_at, :second)
        nil -> nil
      end

    duration = Keyword.get(opts, :duration_minutes) || meeting_type.duration_minutes

    with :ok <- check_fixed_dates(meeting_type),
         :ok <- FixedDates.check_session_length(duration, meeting_type),
         :ok <- check_start(starts_at, now),
         :ok <- check_registration_close(closes_at, starts_at, now),
         {:ok, session} <-
           meeting_type
           |> session_attrs(starts_at, duration, closes_at)
           |> store(meeting_type, now) do
      SeatEffects.broadcast_and_invalidate(session)
      Telemetry.created_by_host(:planned_session)
      {:ok, session}
    end
  end

  def add(_meeting_type, _user_id, _starts_at, _opts), do: {:error, :not_found}

  # The creation takes the schedule lock again, which this transaction then
  # already holds. A session whose jobs cannot be queued is not stored.
  defp store(attrs, meeting_type, now) do
    Repo.transaction(fn ->
      :ok = MeetingConflictQueries.lock_organizer_schedule(meeting_type.user_id)

      with {:ok, stored} <- stored_type(meeting_type),
           :ok <- check_fixed_dates(stored),
           :ok <- PackageDates.check_can_add(stored, now),
           :ok <- OneOffEvents.reopen(stored),
           {:ok, session} <-
             Scheduling.create_group_meeting_with_conflict_check(attrs,
               enforce_booking_limits: false
             ),
           :ok <- schedule_session_effects(session) do
        session
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp stored_type(%{id: id, user_id: user_id}) do
    case MeetingTypes.get_meeting_type(id, user_id) do
      nil -> {:error, :not_found}
      stored -> {:ok, stored}
    end
  end

  @doc """
  Moves when registration for `session`, which `user_id` must own, closes:
  to `closes_at`, or to its start when `nil`.

  Any time up to the start will do, so the host can extend registration,
  reopen it, or close it at once with a time already past. A session that
  has started keeps its close. The booking page follows at once.
  """
  @spec set_registration_close(Meeting.t(), integer(), DateTime.t() | nil, DateTime.t()) ::
          {:ok, Meeting.t()}
          | {:error, :not_found | :session_started | :invalid_registration_close | term()}
  def set_registration_close(session, user_id, closes_at, now \\ Clock.utc_now())

  def set_registration_close(
        %Meeting{planned: true, organizer_user_id: user_id} = session,
        user_id,
        closes_at,
        now
      ) do
    closes_at = closes_at && DateTime.truncate(closes_at, :second)

    cond do
      DateTime.compare(session.start_time, now) != :gt ->
        {:error, :session_started}

      closes_at && DateTime.compare(closes_at, session.start_time) == :gt ->
        {:error, :invalid_registration_close}

      true ->
        with {:ok, updated} <- write_registration_close(session, closes_at, now) do
          SeatEffects.broadcast_and_invalidate(updated)
          {:ok, updated}
        end
    end
  end

  def set_registration_close(_session, _user_id, _closes_at, _now), do: {:error, :not_found}

  # The organiser's participant list moves with the close, or neither does.
  defp write_registration_close(session, closes_at, now) do
    Repo.transaction(fn ->
      with {:ok, updated} <- GroupMeetingQueries.set_registration_closes_at(session, closes_at),
           :ok <- EmailScheduler.reschedule_registration_closed(session, updated, now) do
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Moves `session`, which `user_id` must own, to `starts_at` with everyone
  booked on it, registration closing at `closes_at` (`nil`: at the new
  start), and lasting `:duration_minutes` where given. See
  `Tymeslot.Meetings.SessionMove`.
  """
  @spec move(Meeting.t(), integer(), DateTime.t(), DateTime.t() | nil, keyword()) ::
          {:ok, Meeting.t()} | {:error, SessionMove.error()}
  defdelegate move(session, user_id, starts_at, closes_at, opts \\ []), to: SessionMove

  @doc """
  The type's next session people can still sign up for (`bookable/2`), or
  `nil`. For a package, its first session, and `nil` while it cannot be
  booked (`PackageDates.open?/3`).
  """
  @spec next_open(map(), DateTime.t()) :: Meeting.t() | nil
  def next_open(meeting_type, now \\ Clock.utc_now()),
    do: [meeting_type] |> next_open_by_type(now) |> Map.fetch!(meeting_type.id)

  @doc """
  `next_open/2` for each of `meeting_types`, keyed by type id. The number of
  queries does not grow with the number of types.
  """
  @spec next_open_by_type([map()], DateTime.t()) :: %{integer() => Meeting.t() | nil}
  def next_open_by_type(meeting_types, now \\ Clock.utc_now()) do
    {packages, others} = Enum.split_with(meeting_types, &SeriesSettings.package?/1)
    offered = PackageDates.offered_by_type(packages, now)

    bookable =
      others
      |> upcoming_by_type(now)
      |> Enum.flat_map(fn {_type_id, sessions} -> sessions end)
      |> bookable(now)
      |> Enum.group_by(fn {session, _seats_left} -> session.meeting_type_id end)

    Map.merge(
      Map.new(others, &{&1.id, first_offered(List.first(bookable[&1.id] || []))}),
      Map.new(packages, &{&1.id, first_offered(offered[&1.id])})
    )
  end

  defp first_offered({session, _seats_left}), do: session
  defp first_offered(nil), do: nil

  @doc """
  Cancels a planned session the host owns, through the host's own cancel
  path, which tells everyone booked on it. Every paid seat is refunded in
  full (`:refund_seats`, the host's default), as for any group session the
  host cancels, and every package withdrawn with it once
  (`Tymeslot.MeetingPayments.PackageRefunds`).

  A date of a package somebody is booked on is refused with
  `{:error, :package_booked}`, or `{:error, :package_held}` while they are
  still booking. `withdraw: true` cancels it all the same, for a caller
  withdrawing every date with its meeting type.
  """
  @spec cancel(Meeting.t(), integer(), keyword()) :: {:ok, Meeting.t()} | {:error, term()}
  def cancel(session, user_id, opts \\ [])

  def cancel(%Meeting{planned: true, organizer_user_id: user_id} = session, user_id, opts) do
    # A group session's seat refunds are recorded and made in the background,
    # so none is left pending here (`{:ok, cancelled, :refund_pending}` is
    # never returned).
    case Cancellation.cancel(session, user_id, :refund_seats, Keyword.take(opts, [:withdraw])) do
      {:ok, %Meeting{} = cancelled} -> {:ok, cancelled}
      {:error, reason} -> {:error, reason}
    end
  end

  def cancel(_session, _user_id, _opts), do: {:error, :not_found}

  defp check_fixed_dates(meeting_type) do
    if FixedDates.sessions?(meeting_type), do: :ok, else: {:error, :not_fixed_dates}
  end

  defp check_start(starts_at, now) do
    if DateTime.compare(starts_at, now) == :gt, do: :ok, else: {:error, :start_in_past}
  end

  defp check_registration_close(nil, _starts_at, _now), do: :ok

  defp check_registration_close(closes_at, starts_at, now) do
    if DateTime.compare(closes_at, now) == :gt and DateTime.compare(closes_at, starts_at) != :gt,
      do: :ok,
      else: {:error, :invalid_registration_close}
  end

  # The attributes a first booking would give the slot (organiser, location,
  # video integration, reminders, calendar destination), built by the same
  # `MeetingAttributes.build/1`, then cut back to the slot by
  # `SeatEffects.slot_attrs/2` as a seat's slot is: a session has no booker,
  # so it holds no attendee copies of its texts until participants book in
  # a translated language (`Tymeslot.Meetings.GroupScheduling`).
  defp session_attrs(meeting_type, starts_at, duration, closes_at) do
    %{
      meeting_uid: UUID.generate(),
      form_data: %{},
      start_datetime: starts_at,
      end_datetime: DateTime.add(starts_at, duration, :minute),
      duration_minutes: duration,
      organizer_user_id: meeting_type.user_id,
      meeting_type_id: meeting_type.id
    }
    |> BuildParams.new()
    |> MeetingAttributes.build()
    |> SeatEffects.slot_attrs(meeting_type.name)
    |> Map.merge(%{
      capacity: meeting_type.max_participants,
      planned: true,
      registration_closes_at: closes_at,
      attendee_texts: nil
    })
  end

  # The calendar event, the slot's own jobs (reminders, video room) and the
  # organiser's participant list for when registration closes.
  defp schedule_session_effects(session) do
    with :ok <- EmailScheduler.schedule_registration_closed(session),
         {:ok, _job} <- CalendarJobs.schedule_job(session, "create"),
         {:ok, _defer?} <- SeatEffects.schedule_new_slot_effects(session) do
      :ok
    else
      {:error, reason} = error ->
        Logger.error("Session not planned: its jobs could not be scheduled",
          meeting_id: session.id,
          reason: LogFormat.reason(reason)
        )

        error
    end
  end
end
