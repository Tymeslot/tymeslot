defmodule Tymeslot.Meetings.GroupMeetingQueries do
  @moduledoc """
  Database queries for group meetings: meetings that hold seats for multiple
  participants (meeting types with `max_participants > 1`).

  A group slot is always exactly one live meeting row per
  `(meeting_type_id, start_time)`; these queries locate that row for seat
  booking and for the availability seat overlay.
  """

  import Ecto.Query, warn: false

  alias Ecto.Changeset
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema, as: Participant
  alias Tymeslot.Meetings.UniqueSlot
  alias Tymeslot.Repo

  @doc """
  Fetches the live group meeting for a meeting type at an exact start time,
  locking the row `FOR UPDATE`.

  Must be called inside a transaction; the row lock serialises concurrent
  seat bookings for the same slot.
  """
  @spec get_live_for_update(integer() | nil, DateTime.t()) :: Meeting.t() | nil
  # A meeting whose type was deleted (`meeting_type_id` nilified) has nothing
  # to join: there is no "same meeting type" left to look a slot up by, so
  # every seat lands on a fresh meeting row instead of an unsafe `== nil`
  # comparison.
  def get_live_for_update(nil, %DateTime{}), do: nil

  def get_live_for_update(meeting_type_id, %DateTime{} = start_time) do
    meeting_type_id
    |> live_at_query(start_time)
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  @doc """
  Locks a group meeting row by id `FOR UPDATE`, whatever its status.

  Must be called inside a transaction. Seat cancellation and seat reschedule
  take this lock before counting the remaining participants, so that they
  serialise against `get_live_for_update/2`: a booker joining the slot and the
  last participant leaving it cannot both believe they won.
  """
  @spec lock_for_update(binary()) :: Meeting.t() | nil
  def lock_for_update(meeting_id) when is_binary(meeting_id) do
    Meeting
    |> where([m], m.id == ^meeting_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  @doc """
  Fetches the live group meeting for a meeting type at an exact start time
  without locking.

  Used by read paths (booking-time validation) that only need the meeting's
  identity; the booking transaction itself re-reads the row through
  `get_live_for_update/2`.
  """
  @spec get_live_at(integer() | nil, DateTime.t()) :: Meeting.t() | nil
  def get_live_at(nil, %DateTime{}), do: nil

  def get_live_at(meeting_type_id, %DateTime{} = start_time) do
    meeting_type_id
    |> live_at_query(start_time)
    |> Repo.one()
  end

  @doc """
  Lists live meetings of a meeting type whose start time falls inside the
  given UTC window, ordered by start time.

  Used by the availability seat overlay to find joinable slots.
  """
  @spec list_live_for_type_in_range(integer(), DateTime.t(), DateTime.t()) :: [Meeting.t()]
  def list_live_for_type_in_range(meeting_type_id, %DateTime{} = from_utc, %DateTime{} = to_utc) do
    Meeting
    |> MeetingState.where_slot_live()
    |> where([m], m.meeting_type_id == ^meeting_type_id)
    |> where([m], m.start_time >= ^from_utc and m.start_time <= ^to_utc)
    |> order_by([m], asc: m.start_time)
    |> Repo.all()
  end

  @doc """
  The live sessions a host planned on a fixed-date meeting type
  (`Tymeslot.Meetings.PlannedSessions`), in start order. With `from`, only
  those starting at or after it.
  """
  @spec list_planned_for_type(integer(), DateTime.t() | nil) :: [Meeting.t()]
  def list_planned_for_type(meeting_type_id, from \\ nil) when is_integer(meeting_type_id) do
    Meeting
    |> MeetingState.where_slot_live()
    |> where([m], m.planned and m.meeting_type_id == ^meeting_type_id)
    |> then(fn query -> if from, do: where(query, [m], m.start_time >= ^from), else: query end)
    |> order_by([m], asc: m.start_time)
    |> Repo.all()
  end

  @doc """
  `list_planned_for_type/2` for several meeting types in one query, in start
  order across all of them.
  """
  @spec list_planned_for_types([integer()], DateTime.t() | nil) :: [Meeting.t()]
  def list_planned_for_types(meeting_type_ids, from \\ nil)
  def list_planned_for_types([], _from), do: []

  def list_planned_for_types(meeting_type_ids, from) when is_list(meeting_type_ids) do
    Meeting
    |> MeetingState.where_slot_live()
    |> where([m], m.planned and m.meeting_type_id in ^meeting_type_ids)
    |> then(fn query -> if from, do: where(query, [m], m.start_time >= ^from), else: query end)
    |> order_by([m], asc: m.start_time)
    |> Repo.all()
  end

  @doc """
  Sets when registration for a planned session closes (`nil`: at its
  start). A plain change rather than `MeetingSchema.changeset/2`, which
  asks for the attendee fields a group meeting does not carry.
  """
  @spec set_registration_closes_at(Meeting.t(), DateTime.t() | nil) ::
          {:ok, Meeting.t()} | {:error, Changeset.t()}
  def set_registration_closes_at(%Meeting{planned: true} = session, closes_at) do
    session
    |> Changeset.change(registration_closes_at: closes_at)
    |> Repo.update()
  end

  @doc """
  Sets a shared slot's `attendee_texts`
  (`Tymeslot.ContentTranslations.AttendeeTexts`). A plain change, as
  `set_registration_closes_at/2` is.
  """
  @spec set_attendee_texts(Meeting.t(), map() | nil) ::
          {:ok, Meeting.t()} | {:error, Changeset.t()}
  def set_attendee_texts(%Meeting{} = meeting, texts) do
    meeting
    |> Changeset.change(attendee_texts: texts)
    |> Repo.update()
  end

  @doc """
  Confirms a group meeting a seat hold created (`:awaiting_payment`, see
  `MeetingSchema.group_changeset/2`) once it gains its first real
  participant. That one transition only, as a plain change as
  `set_attendee_texts/2` is; the meeting enters the confirmed-slot unique
  index here, so its constraint is declared. Call with the meeting row
  locked.
  """
  @spec confirm_awaiting_payment(Meeting.t()) :: {:ok, Meeting.t()} | {:error, Changeset.t()}
  def confirm_awaiting_payment(%Meeting{status: :awaiting_payment} = meeting) do
    meeting
    |> Changeset.change(status: :confirmed)
    |> UniqueSlot.constrain()
    |> Repo.update()
  end

  @doc """
  Holds a group meeting a seat hold created (`:awaiting_payment`) for email
  verification once a seat awaiting its booker's verification joins it, with
  that seat's `deadline`, as a slot whose first seat is held is created
  (`MeetingSchema.group_changeset/2`). The meeting enters the slot unique
  index here, so its constraint is declared. Call with the meeting row
  locked.
  """
  @spec hold_awaiting_payment_for_verification(Meeting.t(), DateTime.t()) ::
          {:ok, Meeting.t()} | {:error, Changeset.t()}
  def hold_awaiting_payment_for_verification(
        %Meeting{status: :awaiting_payment} = meeting,
        %DateTime{} = deadline
      ) do
    meeting
    |> Changeset.change(status: :awaiting_verification, verification_deadline_at: deadline)
    |> UniqueSlot.constrain()
    |> Repo.update()
  end

  @doc """
  Returns a group meeting held for verification
  (`hold_awaiting_payment_for_verification/2`) to `:awaiting_payment` once
  its last seat awaiting verification has gone while seat holds remain on
  it, clearing the verification deadline a slot only holds take never
  carries. The meeting leaves the slot unique index, so nothing can
  conflict. Call with the meeting row locked.
  """
  @spec return_to_awaiting_payment(Meeting.t()) :: {:ok, Meeting.t()} | {:error, Changeset.t()}
  def return_to_awaiting_payment(%Meeting{status: :awaiting_verification} = meeting) do
    meeting
    |> Changeset.change(status: :awaiting_payment, verification_deadline_at: nil)
    |> Repo.update()
  end

  @doc """
  Sets `capacity` on a meeting type's future, live group meetings
  (`capacity > 1`, start time after `now`), returning how many were updated.

  A meeting never ends up with a capacity below the seats already taken on
  it (live participants plus the guests they bring, less those who declined, including
  seats awaiting email verification: the count
  `ParticipantQueries.count_seats_held/1` makes, plus the seats held for
  bookers still paying, `Tymeslot.Meetings.SeatHolds`; the SQL below
  restates it, because Ecto's `update/3` takes no subquery in `set:`):
  lowering the limit under that leaves the slot exactly full, and nobody is
  cancelled.

  Counting held seats here is deliberate, though it lets the organiser infer
  them: lowered to 3 on a slot with 2 counted and 2 held seats, the slot's
  capacity becomes 4, and the dashboard reads "2/4 seats taken". Stretching
  only to the counted seats would leave held seats over capacity, to be
  confirmed into a slot already full. The inference reveals no more than the
  public page does, which offers a held seat's place to nobody (a held seat
  takes capacity by design), and nothing about who holds it. Solo meetings
  (`capacity == 1`) are never touched, so a one-to-one booking stays private
  whatever the type becomes.
  """
  @spec set_future_group_capacity(integer(), pos_integer(), DateTime.t()) :: non_neg_integer()
  def set_future_group_capacity(meeting_type_id, capacity, %DateTime{} = now)
      when is_integer(capacity) and capacity > 1 do
    {count, _returning} =
      Meeting
      |> MeetingState.where_slot_live()
      |> where([m], m.meeting_type_id == ^meeting_type_id)
      |> where([m], m.capacity > 1 and m.capacity != ^capacity)
      |> where([m], m.start_time > ^now)
      |> update([m],
        set: [
          capacity:
            fragment(
              """
              -- held seats: unverified ones count against capacity too
              GREATEST(?::integer, (
                SELECT COALESCE(sum(1 + p.unnamed_guests + (
                  SELECT count(*)
                  FROM meeting_guests AS g
                  WHERE g.participant_id = p.id AND g.status <> 'declined'
                )), 0)
                FROM meeting_participants AS p
                WHERE p.meeting_id = ? AND p.cancelled_at IS NULL
              )::integer + (
                SELECT COALESCE(sum(h.seats), 0)
                FROM seat_holds AS h
                WHERE h.meeting_id = ? AND h.status = 'held'
              )::integer)
              """,
              ^capacity,
              m.id,
              m.id
            ),
          updated_at: ^DateTime.truncate(now, :second)
        ]
      )
      |> Repo.update_all([])

    count
  end

  @doc "Creates a group meeting (bookers live in meeting_participants, not attendee_* fields)."
  @spec create_group_meeting(map()) :: {:ok, Meeting.t()} | {:error, Changeset.t()}
  def create_group_meeting(attrs) when is_map(attrs) do
    %Meeting{}
    |> Meeting.group_changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Which of `uids` (calendar event uids) belong to the organiser's group
  meetings with live seats: the events of a loaded calendar window that the
  grid draws locked, whenever their meeting is, in one query for them all.

  A group meeting has live seats while its slot is live
  (`MeetingState.where_slot_live/1`) and at least one participant has not
  cancelled. Its time then belongs to the bookers, so the organiser's
  provider event must not be moved, deleted or re-attended from the grid. A
  session the host planned (`Tymeslot.Meetings.PlannedSessions`) counts from
  the start, before anyone has booked it: people are being offered its time.

  Keyed by `calendar_uid` rather than id because the consumer is the
  calendar grid, which knows provider events, and a Tymeslot booking's
  provider event carries the meeting's `calendar_uid` (never its `uid`, the
  booking's bearer capability).
  """
  @spec group_booking_uids_among(integer(), [String.t()]) :: MapSet.t(String.t())
  def group_booking_uids_among(_user_id, []), do: MapSet.new()

  def group_booking_uids_among(user_id, uids) when is_integer(user_id) and is_list(uids) do
    user_id
    |> live_seats_query()
    |> where([meeting: m], m.calendar_uid in ^uids)
    |> select([meeting: m], m.calendar_uid)
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Whether the organiser's meeting whose calendar event carries `uid` (its
  `calendar_uid`) is a group meeting with live seats.

  The authoritative form of `group_booking_uids_among/2`, for guards that
  must not act on a set assigned when the window was loaded. Another
  organiser's meeting never matches.
  """
  @spec group_booking_uid?(integer(), term()) :: boolean()
  def group_booking_uid?(user_id, uid) when is_integer(user_id) and is_binary(uid) do
    user_id
    |> live_seats_query()
    |> where([meeting: m], m.calendar_uid == ^uid)
    |> Repo.exists?()
  end

  def group_booking_uid?(_user_id, _uid), do: false

  defp live_seats_query(user_id) do
    from(m in Meeting, as: :meeting)
    |> MeetingState.where_slot_live()
    |> where([meeting: m], m.organizer_user_id == ^user_id and m.capacity > 1)
    |> where(
      [meeting: m],
      m.planned or
        exists(
          ParticipantQueries.where_visible(
            from(p in Participant,
              where: p.meeting_id == parent_as(:meeting).id and is_nil(p.cancelled_at),
              select: 1
            )
          )
        )
    )
  end

  defp live_at_query(meeting_type_id, start_time) do
    Meeting
    |> MeetingState.where_slot_live()
    |> where([m], m.meeting_type_id == ^meeting_type_id and m.start_time == ^start_time)
  end
end
