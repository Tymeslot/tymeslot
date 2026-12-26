defmodule Tymeslot.BookingSeries.Plan do
  @moduledoc """
  The sessions a booker asks for, before anything is checked: the meeting
  type, each session's start and end in ascending order, and the two
  timezones the checks need (the host's, which holds a recurring series'
  wall-clock time, and the booker's, which decides the date a start is
  offered under).

  `recurring/4` expands the starts from the first through
  `Tymeslot.BookingSeries.Dates`; `flexible/3` takes the starts the booker
  picked; `package/3` takes a package's own dates, each with its own length;
  `for_request/3` picks between them for a submission. All refuse a session
  count outside the type's (`SeriesSettings.count_range/1`). None checks
  availability: `Tymeslot.BookingSeries.Check` does.

  The plan carries the type's scheduling config
  (`Schedules.booking_config/2`), read once: its `owner_timezone` is the
  host's timezone, and `Check` judges every occurrence against it.
  """

  alias Tymeslot.Availability.Offer
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.BookingSeries.Dates
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.SeriesSettings

  @type t :: %__MODULE__{
          meeting_type: MeetingTypeSchema.t(),
          mode: :recurring | :flexible | :package,
          sessions: [session()],
          organizer_user_id: pos_integer(),
          host_tz: String.t(),
          booker_tz: String.t(),
          config: map()
        }

  @type session :: %{start: DateTime.t(), end: DateTime.t()}

  @typedoc """
  The series a booking submission asks for (`meeting_params.series`).
  `:shown_ends` says when each of `:starts` ended on the booker's page, where
  it listed the host's planned dates.
  """
  @type request ::
          %{mode: :recurring, first_start: DateTime.t(), count: pos_integer()}
          | %{
              required(:mode) => :flexible | :package,
              required(:starts) => [DateTime.t()],
              optional(:shown_ends) => [DateTime.t() | nil]
            }

  @enforce_keys [
    :meeting_type,
    :mode,
    :sessions,
    :organizer_user_id,
    :host_tz,
    :booker_tz,
    :config
  ]
  defstruct @enforce_keys

  @doc """
  The plan for the series a submission asks for. A request in a mode other
  than the type's, or a malformed one, is `{:error, :series_not_offered}`,
  but one for a package the type is not is `{:error, :package_changed}`: the
  host changed it under the booker. So is one whose `:shown_ends` are not when
  the dates end by now, `{:error, :session_length_changed}` where the booker
  chose them one by one.

  Takes the same options as `recurring/4`.
  """
  @spec for_request(MeetingTypeSchema.t(), request() | term(), keyword()) ::
          {:ok, t()}
          | {:error,
             :invalid_count
             | :overlapping_starts
             | :invalid_datetime
             | :series_not_offered
             | :package_changed
             | :session_length_changed}
  def for_request(meeting_type, request, opts \\ []) do
    with {:ok, plan} <- requested(meeting_type, request, opts),
         :ok <- check_shown_ends(plan, request),
         do: {:ok, plan}
  end

  defp requested(
         %MeetingTypeSchema{series_mode: :recurring} = meeting_type,
         %{mode: :recurring, first_start: %DateTime{} = first_start, count: count},
         opts
       ),
       do: recurring(meeting_type, first_start, count, opts)

  defp requested(
         %MeetingTypeSchema{series_mode: :flexible} = meeting_type,
         %{mode: :flexible, starts: starts},
         opts
       )
       when is_list(starts),
       do: with(:ok <- check_starts(starts), do: flexible(meeting_type, starts, opts))

  defp requested(%MeetingTypeSchema{} = meeting_type, %{mode: :package, starts: starts}, opts)
       when is_list(starts),
       do: with(:ok <- check_starts(starts), do: package(meeting_type, starts, opts))

  defp requested(%MeetingTypeSchema{}, _request, _opts), do: {:error, :series_not_offered}

  defp check_shown_ends(%{meeting_type: meeting_type, mode: mode}, %{
         starts: starts,
         shown_ends: [_first | _rest] = ends
       }) do
    shown = for {start, %DateTime{} = shown_end} <- Enum.zip(starts, ends), do: {start, shown_end}

    case {check_ends(meeting_type, shown), mode} do
      {:ok, _mode} -> :ok
      {_changed, :package} -> {:error, :package_changed}
      {changed, _mode} -> changed
    end
  end

  defp check_shown_ends(_plan, _request), do: :ok

  # A date the host has since cancelled has no end to compare: `Check` refuses
  # it, naming it to the booker.
  defp check_ends(_meeting_type, []), do: :ok

  defp check_ends(meeting_type, spans) do
    ends = planned_ends(meeting_type)

    changed? =
      Enum.any?(spans, fn {start, shown_end} ->
        planned_end = Map.get(ends, DateTime.to_unix(start), shown_end)
        DateTime.compare(planned_end, shown_end) != :eq
      end)

    if changed?, do: {:error, :session_length_changed}, else: :ok
  end

  defp check_starts(starts) do
    if Enum.all?(starts, &match?(%DateTime{}, &1)), do: :ok, else: {:error, :invalid_datetime}
  end

  @doc """
  A recurring series of `count` sessions from `first_start`, on the type's
  rhythm (`series_frequency` every `series_interval`). The type must be a
  recurring series type (`series_mode: :recurring`); any other raises.

  Options:

    * `:booker_tz` - the booker's timezone (default: the host's).
    * `:duration_minutes` - the length the booker chose, when the type
      offers several (default: the type's own).
    * `:config` - the type's `Schedules.booking_config/2`, when the caller
      already holds it (default: read here).
  """
  @spec recurring(MeetingTypeSchema.t(), DateTime.t(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, :invalid_count}
  def recurring(
        %MeetingTypeSchema{series_mode: :recurring} = meeting_type,
        %DateTime{} = first_start,
        count,
        opts \\ []
      ) do
    if valid_count?(meeting_type, count) do
      config = config(meeting_type, opts)

      starts =
        Dates.recurring_starts(
          DateTime.shift_zone!(first_start, "Etc/UTC"),
          meeting_type.series_frequency,
          meeting_type.series_interval,
          count,
          config.owner_timezone
        )

      sessions = sessions(starts, duration_minutes(meeting_type, opts))
      {:ok, build(meeting_type, :recurring, sessions, config, opts)}
    else
      {:error, :invalid_count}
    end
  end

  @doc """
  A flexible series of the sessions the booker picked, in any order. Picks
  whose sessions overlap (`[start, end)`) are refused: one booking cannot
  hold the host twice at once.

  A session picked from a type's fixed dates lasts as long as the host
  planned it; any other lasts the meeting's length.

  Takes the same options as `recurring/4`.
  """
  @spec flexible(MeetingTypeSchema.t(), [DateTime.t()], keyword()) ::
          {:ok, t()} | {:error, :invalid_count | :overlapping_starts}
  def flexible(%MeetingTypeSchema{} = meeting_type, starts, opts \\ []) when is_list(starts) do
    sessions =
      starts
      |> Enum.map(&DateTime.shift_zone!(&1, "Etc/UTC"))
      |> Enum.sort(DateTime)
      |> sessions(duration_minutes(meeting_type, opts))
      |> with_planned_ends(meeting_type)

    cond do
      not valid_count?(meeting_type, length(sessions)) ->
        {:error, :invalid_count}

      overlapping?(sessions) ->
        {:error, :overlapping_starts}

      true ->
        {:ok, build(meeting_type, :flexible, sessions, config(meeting_type, opts), opts)}
    end
  end

  @doc """
  All the dates of a package (`Tymeslot.Meetings.PackageDates.sessions/1`),
  each as long as the host planned it. `starts` are the dates the booker was
  shown, in any order; when they are not exactly the package's, or the type
  is no package, or has too few or too many dates to be booked, the answer
  is `{:error, :package_changed}` and the booker has to look again.

  Takes the same options as `recurring/4`, `:duration_minutes` having no
  effect.
  """
  @spec package(MeetingTypeSchema.t(), [DateTime.t()], keyword()) ::
          {:ok, t()} | {:error, :package_changed}
  def package(%MeetingTypeSchema{} = meeting_type, starts, opts \\ []) when is_list(starts) do
    sessions = package_sessions(meeting_type)

    if length(sessions) in SeriesSettings.count_bounds() and same_starts?(starts, sessions),
      do: {:ok, build(meeting_type, :package, sessions, config(meeting_type, opts), opts)},
      else: {:error, :package_changed}
  end

  @doc """
  Whether the host still offers what `plan` asks for, as the type is
  stored: for a package, that it is still one and its dates are still the
  plan's, else `{:error, :package_changed}`; for sessions the booker chose
  among fixed dates, that these have not become a package, else
  `{:error, :series_not_offered}`, and last as long as the plan has them, else
  `{:error, :session_length_changed}`. Always, for any other plan, which is
  answered without a query. Asked under the organiser's schedule lock, which
  every such change takes.
  """
  @spec check_current(t()) ::
          :ok | {:error, :package_changed | :series_not_offered | :session_length_changed}
  def check_current(%__MODULE__{mode: :package} = plan) do
    stored = stored_type(plan)

    if stored && package_sessions(stored) == plan.sessions,
      do: :ok,
      else: {:error, :package_changed}
  end

  def check_current(%__MODULE__{meeting_type: meeting_type} = plan) do
    cond do
      not FixedDates.sessions?(meeting_type) -> :ok
      SeriesSettings.package?(stored_type(plan)) -> {:error, :series_not_offered}
      true -> check_ends(meeting_type, Enum.map(plan.sessions, &{&1.start, &1.end}))
    end
  end

  defp stored_type(%__MODULE__{meeting_type: %{id: id}, organizer_user_id: user_id}),
    do: MeetingTypes.get_meeting_type(id, user_id)

  @doc "The starts of the plan's sessions, in ascending order."
  @spec starts(t()) :: [DateTime.t(), ...]
  def starts(%__MODULE__{sessions: sessions}), do: Enum.map(sessions, & &1.start)

  # None for a type that is no package.
  defp package_sessions(meeting_type) do
    if SeriesSettings.package?(meeting_type),
      do:
        meeting_type
        |> PackageDates.sessions()
        |> Enum.map(&%{start: &1.start_time, end: &1.end_time}),
      else: []
  end

  # A stored start holds whole seconds.
  defp same_starts?(starts, sessions) do
    starts |> Enum.map(&DateTime.to_unix/1) |> Enum.sort() ==
      Enum.map(sessions, &DateTime.to_unix(&1.start))
  end

  # A date the host has since cancelled keeps the type's length; the check
  # refuses it.
  defp with_planned_ends(sessions, meeting_type) do
    if FixedDates.sessions?(meeting_type) do
      ends = planned_ends(meeting_type)
      Enum.map(sessions, &%{&1 | end: Map.get(ends, DateTime.to_unix(&1.start), &1.end)})
    else
      sessions
    end
  end

  defp planned_ends(meeting_type) do
    meeting_type
    |> PlannedSessions.list()
    |> Map.new(&{DateTime.to_unix(&1.start_time), &1.end_time})
  end

  defp sessions(starts, duration),
    do: Enum.map(starts, &%{start: &1, end: DateTime.add(&1, duration, :minute)})

  defp build(meeting_type, mode, sessions, config, opts) do
    %__MODULE__{
      meeting_type: meeting_type,
      mode: mode,
      sessions: sessions,
      organizer_user_id: meeting_type.user_id,
      host_tz: config.owner_timezone,
      booker_tz: Keyword.get(opts, :booker_tz) || config.owner_timezone,
      config: config
    }
  end

  defp config(meeting_type, opts),
    do:
      Keyword.get_lazy(opts, :config, fn ->
        Schedules.booking_config(meeting_type.user_id, meeting_type)
      end)

  defp duration_minutes(meeting_type, opts),
    do: Offer.duration_minutes(meeting_type, nil, Keyword.get(opts, :duration_minutes))

  # The sessions are sorted, so only neighbours can overlap.
  defp overlapping?(sessions) do
    sessions
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [earlier, later] -> DateTime.compare(later.start, earlier.end) == :lt end)
  end

  defp valid_count?(meeting_type, count),
    do: is_integer(count) and count in SeriesSettings.count_range(meeting_type)
end
