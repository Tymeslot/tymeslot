defmodule Tymeslot.Integrations.Calendar.Outlook.LastReads do
  @moduledoc """
  What the published free/busy feed last read live of each Outlook calendar
  its event cache does not hold (`Outlook.UncachedCalendars`).

  The feed's address needs no login, so whoever holds it decides how often it
  is asked for. A calendar is therefore asked at most once every
  two minutes however often the feed is, and requests at the same moment
  share one read.

  The busy times of a read are kept for a day, to be published while a later
  read fails. They are times alone, merged, so that their number is bounded
  by the days read rather than by the events in them. No booking decision may
  use them: the booking page and the submit read every calendar afresh.

  Held in memory on each node: a restart forgets them, and a calendar that
  cannot be read right after one has no last read to fall back on.
  `forget/1` and `keep_only/2` drop those of a calendar the feed no longer
  covers.
  """
  use Tymeslot.Infrastructure.CacheStore,
    table_name: :outlook_last_reads,
    default_ttl: :timer.minutes(2),
    cleanup_interval: :timer.minutes(10)

  alias Tymeslot.Availability.Intervals

  @kept_for :timer.hours(24)

  # Longer than a subscriber that asks once a day takes to ask again, so that
  # its next request still finds when the calendar was first left unread.
  @unread_kept_for :timer.hours(48)

  @typedoc "A calendar, by its integration's id and its own."
  @type calendar :: {integer(), String.t()}

  @type window :: {DateTime.t(), DateTime.t()}

  @doc "How long a calendar is not asked again, in seconds."
  @spec ask_again_after() :: pos_integer()
  def ask_again_after, do: div(@default_ttl, :timer.seconds(1))

  @doc "What became of the last read of `calendar`, made with `read` when it is time for one."
  @spec outcome(calendar(), (-> outcome)) :: outcome when outcome: atom()
  def outcome(calendar, read), do: get_or_compute({:outcome, calendar}, read)

  @doc "What became of the last read of `calendar`, or nil when it is time for another."
  @spec known_outcome(calendar()) :: atom() | nil
  def known_outcome(calendar) do
    case CacheStore.lookup(@table_name, {:outcome, calendar}) do
      {:ok, outcome} -> outcome
      :miss -> nil
    end
  end

  @doc "Records the outcome of a read that was stopped before it could answer."
  @spec record_outcome(calendar(), atom()) :: :ok
  def record_outcome(calendar, outcome), do: put({:outcome, calendar}, outcome)

  @doc """
  Keeps `times`, all the busy time `calendar` has within `window`, as a read
  begun at `read_at` found it.
  """
  @spec keep_times(calendar(), window(), [Intervals.t()], DateTime.t()) :: :ok
  def keep_times(calendar, window, times, read_at) do
    times = for {from, to} <- Intervals.merge(times), do: {unix(from), unix(to)}

    invalidate({:unread_since, calendar})
    put({:times, calendar}, {window, times, read_at}, @kept_for)
  end

  @doc """
  The busy times of `calendar` that overlap `window`, as last read, and when
  that read began, or `:none` when nothing is kept that covers the whole of
  it.
  """
  @spec times(calendar(), window()) :: {:ok, [Intervals.t()], DateTime.t()} | :none
  def times(calendar, {from, to}) do
    with {:ok, {{read_from, read_to}, times, read_at}} <-
           CacheStore.lookup(@table_name, {:times, calendar}),
         true <- Intervals.covers?([{read_from, read_to}], from, to) do
      {:ok,
       for(
         {starts, ends} <- times,
         starts < unix(to) and ends > unix(from),
         do: {DateTime.from_unix!(starts), DateTime.from_unix!(ends)}
       ), read_at}
    else
      _none_or_too_short -> :none
    end
  end

  @doc """
  Since when `calendar` could not be read with nothing kept to publish
  instead: `now` unless recorded before.
  """
  @spec unread_since(calendar(), DateTime.t()) :: DateTime.t()
  def unread_since(calendar, now) do
    since =
      case CacheStore.lookup(@table_name, {:unread_since, calendar}) do
        {:ok, since} -> since
        :miss -> now
      end

    put({:unread_since, calendar}, since, @unread_kept_for)
    since
  end

  @doc "Forgets the times kept of `calendar`, which its provider refuses to show."
  @spec forget_times(calendar()) :: :ok
  def forget_times(calendar) do
    invalidate_together(key: {:times, calendar}, key: {:unread_since, calendar})
    :ok
  end

  @doc "Forgets every calendar of the integration."
  @spec forget(integer()) :: :ok
  def forget(integration_id) do
    invalidate_pattern({:_, {integration_id, :_}})
    :ok
  end

  @doc "Forgets the integration's calendars other than `calendar_ids`."
  @spec keep_only(integer(), [String.t()]) :: :ok
  def keep_only(integration_id, calendar_ids) do
    kept = MapSet.new(calendar_ids)

    @table_name
    |> :ets.select([{{{:"$1", {integration_id, :"$2"}}, :_, :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.reject(fn {_kind, id} -> MapSet.member?(kept, id) end)
    |> Enum.map(fn {kind, id} -> {:key, {kind, {integration_id, id}}} end)
    |> invalidate_together()

    :ok
  end

  defp unix(datetime), do: DateTime.to_unix(datetime)
end
