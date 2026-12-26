defmodule Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars do
  @moduledoc """
  The busy time of an Outlook integration's blocking calendars that its event
  cache does not hold yet, read live from Graph.

  The cache holds a calendar once its delta feed has been read
  (`Outlook.CalendarFeed`): the default calendar's always, every other
  selected calendar's from the first sync that bootstraps its own feed
  (`CalendarFeed.cached?/2`). Until then, and for as long as Graph refuses
  that read, a reader that publishes busy time from the cache must read the
  calendar live, as the booking page reads every calendar
  (`Shared.MultiCalendarFetch`), or its busy time is published as free.

  ## A calendar that cannot be read

  One Graph no longer has is left out, the rows a sync cached of it
  included, as the booking page stops asking for it.

  One Graph refuses adds nothing, since the host's other busy time must not go
  with it, but the rows a sync cached of it before stand, as they do on the
  dashboard. The booking page offers no times at all while a calendar that
  blocks refuses its read, so showing a time known to have been taken as free
  would invite people to ask for one they cannot book.

  Any other failure may pass (`CancellationCheck.passing_failure?/1`, an
  open circuit breaker, a read that takes too long). What a subscriber then
  gets, by what is known of the calendar:

    1. the times last read of it, for up to a day: those of an earlier live
       read (`Outlook.LastReads`), or, when a sync read it later than that,
       the rows it cached before its reads began to fail, which the reader of
       the cache publishes anyway;
    2. with neither, no answer at all (`{:error, :unread}`), since a
       subscriber replaces what it holds with whatever it is given, and would
       show the calendar's busy time as free;
    3. after a day of that, the rest without this calendar, as for a refused
       one, until a read succeeds: a failure that lasts must not take the
       feed away for good.

  A calendar the feed goes without, refused or failing for so long, is
  recorded once (`CalendarFeed.mark_left_out/2`), and its host sees so on the
  connection's card (`left_out/1`).

  The same goes for a calendar there was no time to ask, when so many are
  slow that a subscriber would be kept waiting (`asking_until/0`).
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Availability.Intervals
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Outlook.FeedCalendar
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Outlook.LastReads
  alias Tymeslot.Integrations.Calendar.Outlook.Provider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.CalendarReads
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck

  # How long the times last read are published for, and how long a calendar
  # with none keeps the feed from answering.
  @hours 24

  # How much longer than the one that reads a calendar another request that
  # shares the read may have been under way.
  @begun_before_hours 1

  # A read of one calendar is stopped after this long, well before Graph's own
  # timeout, so that it says itself that it failed, to every request sharing
  # it.
  @read_ms :timer.seconds(10)

  # How long into a request calendars are still asked. With the read then
  # under way it bounds the request, however many calendars there are.
  @ask_ms :timer.seconds(10)

  @type window :: {DateTime.t(), DateTime.t()}

  @typedoc "Turns a calendar's events within a window into the times they make busy."
  @type to_times :: ([CalendarEvent.t()], window() -> [Intervals.t()])

  @typedoc """
  The busy times of calendars, and the uids of the integration's cached rows
  they stand in for.
  """
  @type busy :: %{times: [Intervals.t()], superseded: MapSet.t(String.t())}

  @doc """
  The blocking calendars of `integration` its cache does not hold yet: none
  for an integration that is not Outlook, or that blocks with its default
  calendar alone (nothing selected reads that calendar only), or whose
  other blocking calendars all have a feed read.
  """
  @spec calendars(map()) :: [CalendarEntry.t()]
  def calendars(%{provider: "outlook", calendar_list: calendar_list} = integration) do
    feed_calendar = FeedCalendar.id(integration)

    calendar_list
    |> Selection.blocking_calendars()
    |> Enum.reject(
      &(&1.primary or &1.id in [nil, feed_calendar] or CalendarFeed.cached?(integration, &1.id))
    )
  end

  def calendars(_integration), do: []

  @doc """
  When a request that begins now stops asking calendars, as a monotonic time
  in milliseconds: one limit for all of the host's integrations.
  """
  @spec asking_until() :: integer()
  def asking_until, do: monotonic_ms() + ask_ms()

  @spec ask_ms() :: pos_integer()
  defp ask_ms, do: AppEnv.get_env(:tymeslot, :free_busy_ask_ms, @ask_ms)

  @doc """
  The busy times within `window` of `integration`'s uncached blocking
  calendars (`calendars/1`), or `{:error, :unread}` when one of them is
  unknown for the moment (see the moduledoc). No calendar is asked after
  `asking_until` (`asking_until/0`).

  `to_times` is given each calendar's events as the sync would cache them.
  What it answers may be published for a day, so it leaves out whatever is
  known better from elsewhere by then.

  A calendar whose sync fails can still have rows from when it did not. Once
  a read has answered for it since, those say nothing any more, or a meeting
  moved or deleted meanwhile would stay busy: they are the `superseded` ones.
  A row written since the read, one with a change still to be sent to
  Outlook, and one standing for another blocking calendar's copy of the
  meeting too are not among them.
  """
  @spec busy_times(map(), window(), integer(), to_times()) ::
          {:ok, busy()} | {:error, :unread}
  def busy_times(integration, {from, to} = window, asking_until, to_times) do
    # More than is asked for, so that the times cover the window of a request
    # made a day later, and of one that began before this one and shares its
    # read.
    read_window =
      {DateTime.add(from, -@begun_before_hours, :hour), DateTime.add(to, @hours, :hour)}

    # In no fixed order, or the same slow calendars would use up every
    # request's time and the rest would never be asked.
    integration
    |> calendars()
    |> Enum.shuffle()
    |> CalendarReads.each(Provider.concurrent_reads(), fn calendar ->
      key = {integration.id, calendar.id}

      if monotonic_ms() < asking_until,
        do: LastReads.outcome(key, fn -> read(integration, calendar, read_window, to_times) end),
        else: LastReads.known_outcome(key) || :unasked
    end)
    |> Enum.map(&published(&1, integration, window))
    |> together(integration, window)
  end

  defp together(published, integration, window) do
    if :unread in published do
      {:error, :unread}
    else
      answered = for {:answered, id, times, read_at} <- published, do: {id, times, read_at}

      {:ok,
       %{
         times: Enum.flat_map(answered, fn {_id, times, _read_at} -> times end),
         superseded: superseded(answered, integration, window)
       }}
    end
  end

  defp superseded([], _integration, _window), do: MapSet.new()

  defp superseded(answered, integration, {from, to}) do
    held = FeedHoldings.held_elsewhere(integration, Enum.map(answered, &elem(&1, 0)))

    # A day more at each edge, for the all-day rows of the owner's timezone.
    for {id, _times, read_at} <- answered,
        %{uid: uid} <-
          ProviderCalendarSweepQueries.list_candidates(
            integration.id,
            id,
            DateTime.add(from, -1, :day),
            DateTime.add(to, 1, :day),
            read_at
          ),
        uid not in held,
        into: MapSet.new(),
        do: uid
  end

  @doc """
  Forgets what was last read of the calendars `busy_times/4` does not read
  for `integration` as it stands, once its owner has deselected one or set it
  not to block.
  """
  @spec forget_unused(map()) :: :ok
  def forget_unused(integration),
    do: LastReads.keep_only(integration.id, Enum.map(calendars(integration), & &1.id))

  @doc """
  The calendars of `integration` the published feed goes without, because
  they cannot be read.
  """
  @spec left_out(map()) :: [CalendarEntry.t()]
  def left_out(integration),
    do: integration |> calendars() |> Enum.filter(&CalendarFeed.left_out?(integration, &1.id))

  @doc """
  Forgets what the published feed read, or could not read, of the
  integration's calendars, once its owner has switched the feed off.
  """
  @spec stop_publishing(map()) :: :ok
  def stop_publishing(integration) do
    LastReads.forget(integration.id)
    integration |> left_out() |> Enum.each(&CalendarFeed.mark_read(integration, &1.id))
  end

  # The breaker is asked but not told: a request anybody can make must not
  # open it for every account.
  defp read(integration, calendar, window, to_times) do
    if CalendarCircuitBreaker.refusing?(:outlook) do
      failed(integration, :circuit_open)
    else
      ask(integration, calendar, window, to_times)
    end
  end

  defp ask(integration, calendar, {from, to} = window, to_times) do
    api = Config.outlook_calendar_api_module()
    read_at = DateTime.utc_now()

    # The one retry is made here, inside the read the requests share.
    answer =
      in_time(fn ->
        CalendarReads.once(fn -> api.list_events(integration, calendar.id, from, to) end)
      end)

    case answer do
      {:ok, raw_events} ->
        times = raw_events |> normalise(integration, calendar) |> to_times.(window)
        LastReads.keep_times({integration.id, calendar.id}, window, times, read_at)

        if CalendarFeed.left_out?(integration, calendar.id),
          do: CalendarFeed.mark_read(integration, calendar.id)

        :read

      failure ->
        outcome = failed(integration, reason(failure))
        if outcome in [:refused, :gone], do: LastReads.forget_times({integration.id, calendar.id})
        outcome
    end
  end

  defp in_time(read) do
    task = Tasks.async_nolink(Tymeslot.TaskSupervisor, read)
    limit_ms = AppEnv.get_env(:tymeslot, :free_busy_read_ms, @read_ms)

    case Task.yield(task, limit_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      nil -> {:error, :timeout}
      {:exit, _crash} -> {:error, :server_unresponsive}
    end
  end

  defp normalise(raw_events, integration, calendar) do
    {:ok, events} =
      EventNormaliser.normalise_events(raw_events, %{
        calendar_integration_id: integration.id,
        provider_calendar_id: calendar.id,
        synced_at: DateTime.utc_now()
      })

    events
  end

  defp reason({:error, reason, _message}), do: reason
  defp reason({:error, reason}), do: reason
  defp reason(_other), do: :unexpected_result

  defp failed(integration, reason) do
    Logger.warning("Outlook calendar could not be read for published busy time",
      calendar_integration_id: integration.id,
      reason: LogFormat.reason(reason)
    )

    cond do
      reason in [:not_found, :gone] -> :gone
      CancellationCheck.passing_failure?(reason) -> :failed
      true -> :refused
    end
  end

  # What a calendar adds to the feed: its times as read at a given time, only
  # the rows cached of it (`:rows`), or no answer yet.
  defp published({{:ok, :refused}, calendar}, integration, _window),
    do: leave_out(calendar, integration)

  defp published({{:ok, :gone}, calendar}, _integration, _window),
    do: {:answered, calendar.id, [], DateTime.utc_now()}

  defp published({{:ok, outcome}, calendar}, integration, window)
       when outcome in [:read, :failed, :unasked],
       do: last_read(calendar, integration, window)

  # A crash left no outcome behind.
  defp published({{_ran_or_exit, reason}, calendar}, integration, window) do
    failed(integration, reason)
    LastReads.record_outcome({integration.id, calendar.id}, :failed)
    last_read(calendar, integration, window)
  end

  defp last_read(calendar, integration, window) do
    key = {integration.id, calendar.id}

    with :none <- times_no_sync_followed(integration, calendar, window),
         false <- CalendarFeed.cached_within?(integration, calendar.id, @hours) do
      if CalendarFeed.left_out?(integration, calendar.id) or unread_too_long?(key),
        do: leave_out(calendar, integration),
        else: :unread
    else
      {:ok, times, read_at} -> {:answered, calendar.id, times, read_at}
      true -> :rows
    end
  end

  defp unread_too_long?(key) do
    now = Clock.utc_now()
    DateTime.diff(now, LastReads.unread_since(key, now), :hour) >= @hours
  end

  defp leave_out(calendar, integration) do
    if not CalendarFeed.left_out?(integration, calendar.id) do
      Logger.warning("Outlook calendar left out of the free/busy feed until it can be read",
        calendar_integration_id: integration.id
      )

      CalendarFeed.mark_left_out(integration, calendar.id)
    end

    :rows
  end

  # A sync that read the calendar since left rows that are newer.
  defp times_no_sync_followed(integration, calendar, window) do
    with {:ok, times, read_at} <- LastReads.times({integration.id, calendar.id}, window) do
      if CalendarFeed.cached_since?(integration, calendar.id, read_at),
        do: :none,
        else: {:ok, times, read_at}
    end
  end

  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
