defmodule Tymeslot.Availability.SessionSlots do
  @moduledoc """
  What a fixed-date meeting type offers (`Tymeslot.MeetingTypes.FixedDates`):
  the sessions its host planned (`Tymeslot.Meetings.PlannedSessions`) that
  are still open for registration and have a seat left, in the slot shape
  the booking page already renders for a group type,
  `%{time: key, seats_left: n, capacity: c}`. The key (`Availability.SlotKey`)
  tells two sessions in the hour the booker's clocks repeat apart.

  A package (`Tymeslot.Meetings.PackageDates`) offers one slot, its first
  session's, standing for all of its sessions, and only while every one of
  them can be booked.

  The type's availability schedule plays no part, and neither do the host's
  calendar and bookings: a planned session is the host's own commitment, on
  their calendar from the moment it was planned. Each session is listed
  under the date it starts on in the booker's time zone.
  """

  alias Tymeslot.Availability.SlotKey
  alias Tymeslot.Clock
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes.SeriesSettings

  @doc "The open sessions starting on `date` in `user_timezone`."
  @spec day_slots(map(), Date.t(), String.t(), DateTime.t()) :: [map()]
  def day_slots(meeting_type, %Date{} = date, user_timezone, now \\ Clock.utc_now()) do
    meeting_type
    |> range_slots(date, date, user_timezone, now)
    |> Map.fetch!(Date.to_iso8601(date))
  end

  @doc """
  `day_slots/4` for every day in `start_date..end_date`, keyed by ISO 8601
  date, from one read of the sessions.
  """
  @spec range_slots(map(), Date.t(), Date.t(), String.t(), DateTime.t()) :: %{
          String.t() => [map()]
        }
  def range_slots(meeting_type, start_date, end_date, user_timezone, now \\ Clock.utc_now()) do
    by_date =
      meeting_type
      |> open_sessions(user_timezone, now)
      |> Enum.group_by(
        fn {local_start, _session, _seats_left} -> DateTime.to_date(local_start) end,
        fn {local_start, session, seats_left} ->
          %{
            time: SlotKey.format(local_start),
            seats_left: seats_left,
            capacity: session.capacity
          }
        end
      )

    Map.new(
      Date.range(start_date, end_date),
      &{Date.to_iso8601(&1), Map.get(by_date, &1, [])}
    )
  end

  @doc """
  Which days in `start_date..end_date` have an open session, as the map of
  ISO 8601 dates to booleans the booking calendar reads.
  """
  @spec days(map(), Date.t(), Date.t(), String.t(), DateTime.t()) :: %{String.t() => boolean()}
  def days(meeting_type, start_date, end_date, user_timezone, now \\ Clock.utc_now()) do
    open_days =
      meeting_type
      |> open_sessions(user_timezone, now)
      |> MapSet.new(fn {local_start, _session, _seats_left} -> DateTime.to_date(local_start) end)

    Map.new(
      Date.range(start_date, end_date),
      &{Date.to_iso8601(&1), MapSet.member?(open_days, &1)}
    )
  end

  @doc """
  The ids of those `meeting_types` that have a session anyone can still
  sign up for, or are a package that can be booked. The number of queries
  does not grow with the number of types.
  """
  @spec open_type_ids([map()], DateTime.t()) :: MapSet.t(integer())
  def open_type_ids(meeting_types, now \\ Clock.utc_now()) do
    meeting_types
    |> offered(now)
    |> MapSet.new(fn {session, _left} -> session.meeting_type_id end)
  end

  defp open_sessions(meeting_type, user_timezone, now) do
    for {session, seats_left} <- offered([meeting_type], now),
        do: {DateTime.shift_zone!(session.start_time, user_timezone), session, seats_left}
  end

  # The sessions `meeting_types` offer, each with its seats left.
  defp offered(meeting_types, now) do
    {packages, others} = Enum.split_with(meeting_types, &SeriesSettings.package?/1)

    one_by_one =
      others
      |> PlannedSessions.upcoming_by_type(now)
      |> Enum.flat_map(fn {_type_id, sessions} -> sessions end)
      |> with_seats_left(now)

    one_by_one ++ (packages |> PackageDates.offered_by_type(now) |> Map.values())
  end

  # The sessions open for registration with a seat left, each with its seats
  # left, counted for all of them in one query.
  defp with_seats_left(sessions, now) do
    open = Enum.filter(sessions, &PlannedSessions.open?(&1, now))
    seats_left = Seats.seats_left_by_meeting(open)

    open
    |> Enum.map(&{&1, Map.fetch!(seats_left, &1.id)})
    |> Enum.filter(fn {_session, left} -> left > 0 end)
  end
end
