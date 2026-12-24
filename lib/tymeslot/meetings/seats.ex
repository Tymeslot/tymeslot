defmodule Tymeslot.Meetings.Seats do
  @moduledoc """
  Seat arithmetic for group meetings.

  A meeting's taken seats are its live participants plus the guests they
  bring, by email address or only counted (`unnamed_guests`), so a booking
  with G guests consumes `1 + G` seats. Its capacity is
  measured against the seats it occupies: those, plus seats awaiting email
  verification and the seats held for bookers still paying
  (`Tymeslot.Meetings.SeatHolds`), which the organiser is not shown. A guest who declines
  gives their seat back (`holds_seat?/1`); answering yes again takes one only
  while one is free (`Tymeslot.Meetings.Guests.record_rsvp/2`). Query work is
  delegated to `Tymeslot.Meetings.ParticipantQueries` and `SeatHolds` and
  added up here, so neither table's queries count the other's. The
  arithmetic and the traffic-light thresholds live here so availability,
  booking and the themes all share one definition.

  What a booking page says about a slot's seats is the organiser's choice,
  made per meeting type (`show_seat_availability`, `last_spots_threshold`)
  and decided once by `display/3`.
  """

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.SeatHolds

  # A slot turns amber at half or fewer seats remaining, and red at 20% or
  # fewer (or on the very last seat).
  @amber_threshold 0.5
  @red_threshold 0.2

  @doc """
  Seats taken on a meeting: live participants plus their guests who hold a
  seat. Visible: excludes seats awaiting email verification, and the seats
  held for bookers still paying (`Tymeslot.Meetings.SeatHolds`), who are
  not on the meeting yet: the count to tell the organiser.
  """
  @spec seats_taken(binary()) :: non_neg_integer()
  def seats_taken(meeting_id), do: ParticipantQueries.count_seats_taken(meeting_id)

  @doc """
  Seats occupied on a meeting, what its capacity is measured against:
  `seats_taken/1` plus the seats awaiting email verification and the seats
  held for bookers still paying.
  """
  @spec seats_occupied(binary()) :: non_neg_integer()
  def seats_occupied(meeting_id),
    do: ParticipantQueries.count_seats_held(meeting_id) + SeatHolds.seats_held(meeting_id)

  @doc """
  Seats taken from already-loaded participant and guest lists: the
  participants, the guests they bring without an address, and the guests in
  `guests` who hold a seat.

  For callers that already hold a meeting's preloaded associations (the
  dashboard meeting cards) and would otherwise re-derive this count
  themselves — which risks drifting from `seats_taken/1`, the query-backed
  definition, as either one's counting rule changes.
  """
  @spec seats_taken(list(), list()) :: non_neg_integer()
  def seats_taken(participants, guests) when is_list(participants) and is_list(guests),
    do: Enum.reduce(participants, Enum.count(guests, &holds_seat?/1), &(own_seats(&1) + &2))

  defp own_seats(%{unnamed_guests: unnamed}) when is_integer(unnamed), do: 1 + unnamed
  defp own_seats(_participant), do: 1

  @doc "Whether a guest holds a seat: every guest does, until they decline."
  @spec holds_seat?(map()) :: boolean()
  def holds_seat?(%{status: :declined}), do: false
  def holds_seat?(_guest), do: true

  @doc """
  Seats still free on a meeting, never negative. The organiser may lower
  `max_participants` below the seats already booked; existing bookings
  stand and the slot simply reads as full. Held: seats awaiting email
  verification and seats held for bookers still paying count against
  capacity (`seats_occupied/1`).
  """
  @spec seats_left(MeetingSchema.t(), pos_integer()) :: non_neg_integer()
  def seats_left(%MeetingSchema{id: meeting_id}, max_participants)
      when is_integer(max_participants) do
    max(max_participants - seats_occupied(meeting_id), 0)
  end

  @doc """
  Live participants and seats taken (`seats_taken/1`'s count) on each of
  `meeting_ids`, in one query rather than one per meeting. Visible, like
  `seats_taken/1`: the counts to tell the organiser, leaving out seats
  awaiting email verification and seats held for bookers still paying.
  Every id is in the result; one nobody is booked on, or that only holds
  occupy, counts zero of each. What a slot still takes is
  `seats_left_by_meeting/1`'s.
  """
  @spec counts_by_meeting([binary()]) :: %{
          binary() => %{participants: non_neg_integer(), seats_taken: non_neg_integer()}
        }
  def counts_by_meeting(meeting_ids) do
    counts = ParticipantQueries.counts_by_meeting(meeting_ids)
    Map.new(meeting_ids, &{&1, Map.get(counts, &1, %{participants: 0, seats_taken: 0})})
  end

  @doc """
  `seats_left/2` for each of `meetings` against its own `capacity`, keyed by
  meeting id, in two queries. Held, like `seats_left/2`.
  """
  @spec seats_left_by_meeting([MeetingSchema.t()]) :: %{binary() => non_neg_integer()}
  def seats_left_by_meeting(meetings) do
    occupied = meetings |> Enum.map(& &1.id) |> seats_occupied_by_meeting()
    Map.new(meetings, &{&1.id, max(&1.capacity - Map.fetch!(occupied, &1.id), 0)})
  end

  @doc """
  `seats_occupied/1` for each of `meeting_ids`, in two queries. Every id is
  in the result.
  """
  @spec seats_occupied_by_meeting([binary()]) :: %{binary() => non_neg_integer()}
  def seats_occupied_by_meeting(meeting_ids) do
    counts = ParticipantQueries.held_counts_by_meeting(meeting_ids)
    held = SeatHolds.seats_held_by_meeting(meeting_ids)

    Map.new(meeting_ids, fn id ->
      taken = counts |> Map.get(id, %{seats_taken: 0}) |> Map.fetch!(:seats_taken)
      {id, taken + Map.get(held, id, 0)}
    end)
  end

  @doc """
  Map of meeting `start_time` to seats taken for live meetings of the given
  meeting type whose start falls in `[from_utc, to_utc)`. Slots with
  neither participants nor seat holds are absent from the map. Held:
  includes seats awaiting email verification and the seats held for
  bookers still paying (the public capacity).
  """
  @spec seat_counts_for_range(integer(), DateTime.t(), DateTime.t()) ::
          %{DateTime.t() => non_neg_integer()}
  def seat_counts_for_range(meeting_type_id, from_utc, to_utc) do
    Map.merge(
      ParticipantQueries.seat_counts_for_range(meeting_type_id, from_utc, to_utc),
      SeatHolds.seats_held_for_range(meeting_type_id, from_utc, to_utc),
      fn _start, booked, held -> booked + held end
    )
  end

  @doc """
  Traffic-light level for a slot with `seats_left` of `capacity` remaining.

    * `:red` — last seat, or 20% or fewer seats remaining
    * `:amber` — half or fewer seats remaining
    * `:green` — more than half the seats free

  Callers never pass `seats_left <= 0`: full slots are hidden before the
  traffic light is consulted.
  """
  @spec seat_level(pos_integer(), pos_integer()) :: level()
  def seat_level(seats_left, capacity)
      when seats_left == 1 or seats_left / capacity <= @red_threshold,
      do: :red

  def seat_level(seats_left, capacity) when seats_left / capacity <= @amber_threshold,
    do: :amber

  def seat_level(_seats_left, _capacity), do: :green

  @typedoc """
  What a seat's leaving did to its slot, for the organiser's email about it:
  `:goes_ahead` while other seats remain; `:freed` when it was the last seat
  and the meeting was cancelled, its time free again; `:held` when it was
  the last confirmed seat but seats awaiting their bookers' email
  verification remain, so the meeting is off for the organiser while the
  time stays taken (`Tymeslot.Bookings.SeatRelease`); `:already_held` when
  another leaver, gone at the same moment, had held it so already, and told
  the organiser: the seat's own email still says nobody is left, and the
  organiser gets none about it.
  """
  @type slot_outcome :: :goes_ahead | :freed | :held | :already_held

  @typedoc """
  What a booking page shows on a group slot: the traffic-light `level` when
  the organiser shows availability, and the exact `spots_left` once the
  slot is down to the organiser's last-spots threshold. `nil` shows nothing.
  """
  @type display :: %{level: level() | nil, spots_left: pos_integer() | nil} | nil
  @type level :: :green | :amber | :red

  @doc """
  What a booking page shows on a slot with `seats_left` of `capacity` free,
  under the meeting type's display settings.
  """
  @spec display(pos_integer(), pos_integer(), map()) :: display()
  def display(seats_left, capacity, settings) do
    level =
      if Map.get(settings, :show_seat_availability, true),
        do: seat_level(seats_left, capacity)

    spots_left =
      if last_spots?(seats_left, Map.get(settings, :last_spots_threshold)), do: seats_left

    if level || spots_left, do: %{level: level, spots_left: spots_left}
  end

  defp last_spots?(seats_left, threshold) when is_integer(threshold), do: seats_left <= threshold
  defp last_spots?(_seats_left, _threshold), do: false
end
