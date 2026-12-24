defmodule Tymeslot.Meetings.PackageDates do
  @moduledoc """
  The dates of a package: a fixed-date group type whose planned sessions
  (`Tymeslot.Meetings.PlannedSessions`) are booked all together
  (`Tymeslot.MeetingTypes.SeriesSettings.package?/1`).

  Its dates are all the type's live planned sessions, past ones included.
  A booker buys every one of them, so:

    * it can be booked only while every date can (`open?/3`);
    * none of its dates takes a seat on its own (`check_single_seat/1`);
    * once anyone is booked on it (`booked?/2`) the host can neither add nor
      cancel a date, only move one with everyone on it
      (`Tymeslot.Meetings.SessionMove`);
    * once a date has started none can be added: a later booker could no
      longer have them all.

  `check_can_add/2` and `check_can_cancel/2` read the bookings as they
  stand. A caller about to write asks them while holding the organiser's
  schedule lock (`MeetingConflictQueries.lock_organizer_schedule/1`), which
  every booking takes, in the transaction of its write. Deleting the meeting
  type, deleting the event in the host's own calendar app and deleting the
  account do not ask: those dates go whoever is booked.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.SeriesSettings

  @type lock :: :booked | :held | nil
  @type cancel_refusal :: :package_booked | :package_held
  @type add_refusal :: :package_booked | :package_started | :too_many_dates

  @doc "The dates of `meeting_type`, in start order, past ones included."
  @spec sessions(map()) :: [Meeting.t()]
  def sessions(meeting_type), do: PlannedSessions.list(meeting_type)

  @doc """
  Whether a package with the dates `sessions` can be booked at `now`: it
  has as many as a series may have (`SeriesSettings.count_bounds/0`), and
  each is open for sign-up with a seat left, by `seats_left_by_id`
  (`Seats.seats_left_by_meeting/1`).
  """
  @spec open?([Meeting.t()], %{binary() => non_neg_integer()}, DateTime.t()) :: boolean()
  def open?(sessions, seats_left_by_id, now) do
    length(sessions) in SeriesSettings.count_bounds() and
      Enum.all?(sessions, fn session ->
        PlannedSessions.open?(session, now) and Map.fetch!(seats_left_by_id, session.id) > 0
      end)
  end

  @doc """
  What each of `packages` offers a booker: its first date, standing for all
  of them, with the seats left on the date that has fewest, keyed by type
  id. A package that cannot be booked (`open?/3`) is absent. Three queries,
  whatever the number of packages, and none without any.
  """
  @spec offered_by_type([map()], DateTime.t()) :: %{integer() => {Meeting.t(), pos_integer()}}
  def offered_by_type(packages, now) do
    sessions_by_type = PlannedSessions.list_by_type(packages)

    seats_left =
      sessions_by_type |> Map.values() |> List.flatten() |> Seats.seats_left_by_meeting()

    for {type_id, sessions} <- sessions_by_type, open?(sessions, seats_left, now), into: %{} do
      fewest = sessions |> Enum.map(&Map.fetch!(seats_left, &1.id)) |> Enum.min()
      {type_id, {hd(sessions), fewest}}
    end
  end

  @doc """
  `meeting_types` with each package's number of dates on it
  (`:package_dates_count`), which a page shows in place of one length: the
  dates of a package have lengths of their own. One query, and none without a
  package.
  """
  @spec put_counts([map()]) :: [map()]
  def put_counts(meeting_types) do
    case Enum.filter(meeting_types, &SeriesSettings.package?/1) do
      [] ->
        meeting_types

      packages ->
        sessions_by_type = PlannedSessions.list_by_type(packages)

        Enum.map(meeting_types, fn type ->
          if SeriesSettings.package?(type),
            do: %{type | package_dates_count: length(Map.get(sessions_by_type, type.id, []))},
            else: type
        end)
    end
  end

  @doc """
  Whether anyone is booked on a date of `meeting_type` that has not ended,
  a booker still paying included (`Seats.seats_occupied/1`). For any
  fixed-date group type, package or not.
  """
  @spec booked?(map(), DateTime.t()) :: boolean()
  def booked?(meeting_type, now \\ Clock.utc_now()),
    do: meeting_type |> sessions() |> any_booked?(now)

  defp any_booked?(sessions, now) do
    sessions
    |> Enum.reject(&ended?(&1, now))
    |> Enum.map(& &1.id)
    |> Seats.seats_occupied_by_meeting()
    |> Enum.any?(fn {_id, occupied} -> occupied > 0 end)
  end

  @doc """
  Who keeps the dates of `meeting_type` from changing, for telling the host:
  `:booked` when people are booked on one that has not ended, `:held` when
  only a booker who has not finished is (still paying, or still to confirm
  their email), so it may lift by itself, and nil when nobody is. It is
  `booked?/2` with the reason.
  """
  @spec lock(map(), DateTime.t()) :: lock()
  def lock(meeting_type, now \\ Clock.utc_now()),
    do: Map.fetch!(locks(%{meeting_type.id => sessions(meeting_type)}, now), meeting_type.id)

  @doc """
  `meetings` with what keeps each from being cancelled on it
  (`:package_lock`, as `lock/2`), for a list that shows it: only a date of a
  package has one. A handful of queries, whatever the number of meetings, and
  none without a planned one still to end.
  """
  @spec put_locks([Meeting.t()], DateTime.t()) :: [Meeting.t()]
  def put_locks(meetings, now \\ Clock.utc_now()) do
    type_ids =
      for %{planned: true, meeting_type_id: id} = meeting <- meetings,
          is_integer(id) and not ended?(meeting, now),
          uniq: true,
          do: id

    case MeetingTypeQueries.package_ids(type_ids) do
      [] ->
        meetings

      package_ids ->
        locks =
          package_ids |> Enum.map(&%{id: &1}) |> PlannedSessions.list_by_type() |> locks(now)

        Enum.map(meetings, fn
          %{planned: true} = date -> %{date | package_lock: locks[date.meeting_type_id]}
          meeting -> meeting
        end)
    end
  end

  defp locks(sessions_by_type, now) do
    ids_by_type =
      Map.new(sessions_by_type, fn {type_id, sessions} ->
        {type_id, for(session <- sessions, not ended?(session, now), do: session.id)}
      end)

    ids = ids_by_type |> Map.values() |> List.flatten()
    booked = Seats.counts_by_meeting(ids)
    occupied = Seats.seats_occupied_by_meeting(ids)

    Map.new(ids_by_type, fn {type_id, ids} ->
      cond do
        Enum.any?(ids, &(booked[&1].seats_taken > 0)) -> {type_id, :booked}
        Enum.any?(ids, &(occupied[&1] > 0)) -> {type_id, :held}
        true -> {type_id, nil}
      end
    end)
  end

  defp ended?(session, now), do: DateTime.compare(session.end_time, now) != :gt

  @doc "Whether the host may add a date to `meeting_type`; always, when it is no package."
  @spec check_can_add(map(), DateTime.t()) :: :ok | {:error, add_refusal()}
  def check_can_add(meeting_type, now \\ Clock.utc_now()) do
    if SeriesSettings.package?(meeting_type),
      do: meeting_type |> sessions() |> check_room(now),
      else: :ok
  end

  defp check_room(sessions, now) do
    cond do
      any_booked?(sessions, now) -> {:error, :package_booked}
      Enum.any?(sessions, &started?(&1, now)) -> {:error, :package_started}
      length(sessions) >= SeriesSettings.count_bounds().last -> {:error, :too_many_dates}
      true -> :ok
    end
  end

  defp started?(session, now), do: DateTime.compare(session.start_time, now) != :gt

  @doc """
  Whether the host may cancel `session`: always, unless it is a date of a
  package somebody is booked on (`:package_booked`), or is booking
  (`:package_held`), told apart as by `lock/2`. A meeting the host did not
  plan is no date of one, which is answered without a query, and neither is a
  date whose meeting type is gone.
  """
  @spec check_can_cancel(Meeting.t(), DateTime.t()) :: :ok | {:error, cancel_refusal()}
  def check_can_cancel(session, now \\ Clock.utc_now())

  def check_can_cancel(%Meeting{} = session, now) do
    package = stored_package(session)

    case package && lock(package, now) do
      nil -> :ok
      :booked -> {:error, :package_booked}
      :held -> {:error, :package_held}
    end
  end

  @doc """
  Whether a seat on `session` can be booked, held or moved to on its own:
  always, unless it is a date of a package. Asked while holding the
  organiser's schedule lock, which making a type a package takes
  (`Tymeslot.MeetingTypes.FixedDates.check_package_kept/2`), so the type
  cannot change before the seat commits. A meeting the host did not plan is
  answered without a query.
  """
  @spec check_single_seat(Meeting.t()) :: :ok | {:error, :package_only}
  def check_single_seat(%Meeting{} = session),
    do: if(stored_package(session), do: {:error, :package_only}, else: :ok)

  # The package `session` is a date of, as stored, or nil.
  defp stored_package(%Meeting{planned: true, meeting_type_id: type_id} = session)
       when is_integer(type_id) do
    meeting_type = MeetingTypes.get_meeting_type(type_id, session.organizer_user_id)
    if SeriesSettings.package?(meeting_type), do: meeting_type
  end

  defp stored_package(%Meeting{}), do: nil
end
