defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarFeed do
  @moduledoc """
  The delta feeds an Outlook integration's cache is kept by: one per
  calendar it caches.

  `:default` is the feed of the account's default calendar,
  `/me/calendarView/delta`, whose link is `graph_delta_link`. Every other
  selected calendar, the account's own and the ones other people share with
  it, has a feed of its own, `{:calendar, id}`, reading
  `/me/calendars/{id}/calendarView/delta`, stored in `graph_calendar_feeds`
  under the calendar's id: its delta link (`"delta_link"`), when the
  bootstrap that issued it ran (`"bootstrapped_at"`), the precedence of the
  feeds it decided its rows by then (`"precedence"`), when its last read
  failed, how many reads in a row have, and when the first of those did
  (`"failed_at"`, `"failures"` and `"failing_since"`, nil once one succeeds),
  since when the published free/busy feed goes without it, if it does
  (`"left_out_since"`, `mark_left_out/2`), the copies of meetings it yielded to another
  feed (`"yielded"`, `Outlook.FeedHoldings`) and, while a sweep after a
  bootstrap is still owed, when that read began (`"unswept_since"`,
  `Outlook.FeedSweep`). The default calendar's id keeps only the last two. Each feed's rows are
  filed under its calendar's id, but for the meetings another feed stands
  for.

  A calendar never bootstrapped has never been read. Its first bootstrap
  caches what it finds and takes what each event shows as the starting
  point of the meeting linked to it, without reconciling it
  (`first_read?/2`, `Sync.accept_calendar_timing/2`): what it would see as
  changed may have changed months ago, while nothing was reading the
  calendar, and acting on it now would move or cancel bookings and tell
  their guests. Every later read, delta or bootstrap, reconciles as the
  default feed's does, against that starting point. A feed whose link Graph
  stopped honouring keeps its entry, with no link, so its next bootstrap is
  one of those.

  A calendar whose last read failed is not taken to be cached
  (`cached?/2`), so a reader that must not publish its busy time as free
  reads it live (`Outlook.UncachedCalendars`) until a read succeeds. A
  calendar whose reads keep failing is read again less and less often
  (`read_due?/2`), down to once every six hours, rather than in full at
  every sync.

  Graph sends change notifications for the account's own calendars only
  (the integration's subscription on `me/events`), never for one shared
  under delegated permissions, so the shared ones are read when the
  scheduled sync runs, as every feed is.

  Calendar feeds run only once discovery has named the default calendar
  (`FeedCalendar.id/1`): before that, the default could be any of the
  selected calendars, and its events would be cached twice.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.Outlook.DeltaSync
  alias Tymeslot.Integrations.Calendar.Outlook.FeedCalendar
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast

  @typedoc "A feed: the default calendar's, or another calendar's by its id."
  @type t :: :default | {:calendar, String.t()}

  @unnamed "primary"

  # A calendar whose reads keep failing waits this long after its second
  # failure in a row, twice as long after each further one, up to the most.
  @first_retry_wait_minutes 30
  @longest_retry_wait_minutes 6 * 60

  @doc """
  The feeds of the integration's selected calendars other than its default:
  none until discovery has named the default.
  """
  @spec calendar_feeds(CalendarIntegrationSchema.t()) :: [t()]
  def calendar_feeds(%CalendarIntegrationSchema{} = integration) do
    case FeedCalendar.id(integration) do
      @unnamed ->
        []

      default_id ->
        integration.calendar_list
        |> Selection.selected_calendars()
        |> Enum.map(& &1.id)
        |> Enum.reject(&(&1 in [nil, "", default_id]))
        |> Enum.uniq()
        |> Enum.map(&{:calendar, &1})
    end
  end

  @doc "The id of the calendar the feed's rows are filed under."
  @spec calendar_id(CalendarIntegrationSchema.t(), t()) :: String.t()
  def calendar_id(integration, :default), do: FeedCalendar.id(integration)
  def calendar_id(_integration, {:calendar, id}), do: id

  @doc "The Graph path a new delta read of the feed starts from."
  @spec delta_path(t()) :: String.t()
  def delta_path(:default), do: "/me/calendarView/delta"
  def delta_path({:calendar, id}), do: "/me/calendars/#{HTTP.segment(id)}/calendarView/delta"

  @doc "The feed's stored delta link, or nil when it has none."
  @spec link(CalendarIntegrationSchema.t(), t()) :: String.t() | nil
  def link(integration, :default), do: integration.graph_delta_link
  def link(integration, {:calendar, id}), do: stored(integration, id)["delta_link"]

  @doc """
  Whether the feed's next bootstrap is its first read of the calendar, and so
  caches without reconciling meetings (see the moduledoc). The default feed's
  never is.
  """
  @spec first_read?(CalendarIntegrationSchema.t(), t()) :: boolean()
  def first_read?(_integration, :default), do: false

  def first_read?(integration, {:calendar, id}),
    do: not Map.has_key?(stored(integration, id) || %{}, "bootstrapped_at")

  @doc """
  When the bootstrap that issued the feed's link ran, or nil when that is
  not recorded.
  """
  @spec bootstrapped_at(CalendarIntegrationSchema.t(), t()) :: DateTime.t() | nil
  def bootstrapped_at(integration, :default), do: integration.last_full_sync_at

  def bootstrapped_at(integration, {:calendar, id}),
    do: stored_time(integration, id, "bootstrapped_at")

  @doc """
  Stores `link`, the delta link a delta read of the feed ended with. Nil
  clears it, so that the next read bootstraps the feed again.

  A calendar feed is written only while it is stored: one dropped during
  the read (`drop_unselected/1`) stays dropped, so that the calendar, once
  selected again, is read afresh and silently (`first_read?/2`) rather than
  from where this read left off.
  """
  @spec store_link(CalendarIntegrationSchema.t(), t(), String.t() | nil) ::
          :ok | {:error, Ecto.Changeset.t()}
  def store_link(integration, :default, link) do
    case CalendarIntegrationWebhookQueries.update_delta_link(integration, link) do
      {:ok, _updated} -> :ok
      {:error, _changeset} = error -> error
    end
  end

  def store_link(integration, {:calendar, id}, link) do
    fields = %{"delta_link" => link, "failed_at" => nil, "failures" => nil}

    # A link cleared says nothing of the rows: those of a calendar whose reads
    # were failing are as old as they were.
    fields =
      if link,
        do: Map.merge(fields, %{"failing_since" => nil, "left_out_since" => nil}),
        else: fields

    CalendarIntegrationWebhookQueries.put_calendar_feed(integration, id, fields,
      existing_only: true
    )
  end

  @doc """
  Records that a read of the calendar feed `feed` failed just now, so the
  calendar is not taken to be cached (`cached?/2`) until one succeeds, and
  is not read again until its wait is over (`read_due?/2`).
  """
  @spec mark_failed(CalendarIntegrationSchema.t(), {:calendar, String.t()}) :: :ok
  def mark_failed(integration, {:calendar, id}) do
    now = DateTime.to_iso8601(DateTime.utc_now(:second))
    failures = failures(integration, id)

    CalendarIntegrationWebhookQueries.put_calendar_feed(integration, id, %{
      "failed_at" => now,
      "failures" => failures + 1,
      "failing_since" => failing_since(stored(integration, id), failures, now)
    })
  end

  # Entries written before it was recorded tell when their last read failed,
  # which is when the first did only if there was one.
  defp failing_since(%{"failing_since" => since}, _failures, _now) when is_binary(since),
    do: since

  defp failing_since(_entry, 0, now), do: now
  defp failing_since(entry, 1, _now), do: entry["failed_at"]
  defp failing_since(_entry, _failures, _now), do: nil

  @doc """
  Whether a sync reads the feed now. A calendar whose last read failed is
  read again at the next sync, then, while its reads keep failing, after a
  wait that doubles with each failure, from
  #{@first_retry_wait_minutes} minutes up to #{@longest_retry_wait_minutes}
  minutes: a calendar Graph will not serve whole (past the page cap, say)
  would otherwise be read in full, and fail, at every sync. Free/busy reads
  it live meanwhile (`cached?/2`). The default feed's is always due.
  """
  @spec read_due?(CalendarIntegrationSchema.t(), t(), DateTime.t()) :: boolean()
  def read_due?(integration, feed, now \\ DateTime.utc_now())
  def read_due?(_integration, :default, _now), do: true

  def read_due?(integration, {:calendar, id}, now) do
    with failures when failures > 1 <- failures(integration, id),
         value when is_binary(value) <- stored(integration, id)["failed_at"],
         {:ok, failed_at, _offset} <- DateTime.from_iso8601(value) do
      wait =
        min(@first_retry_wait_minutes * 2 ** (failures - 2), @longest_retry_wait_minutes)

      DateTime.diff(now, failed_at, :minute) >= wait
    else
      _first_failure_or_none -> true
    end
  end

  # The reads in a row that failed; one for a failure recorded without a count.
  defp failures(integration, id) do
    case stored(integration, id) do
      %{"failures" => count} when is_integer(count) -> count
      %{"failed_at" => failed_at} when is_binary(failed_at) -> 1
      _never_failed -> 0
    end
  end

  @doc """
  Whether the feed's link is due to be replaced by a bootstrap: the link is
  old enough (`DeltaSync.rebootstrap_due?/2`), or, for a calendar feed, the
  precedence of the feeds holding copies of one meeting
  (`FeedHoldings.ranks/1`) changed since its bootstrap, as when a calendar
  is set to block availability or not. A feed that ranked below another
  when it read its copy of a meeting left the row to the other, and only
  another read of the copy decides again: a delta read reports changed
  events only, so it would leave the row with a holder that no longer ranks
  first, possibly one whose busy time free/busy leaves out. The default feed
  never needs it, as it yields a row only while its calendar does not
  block, and only to a calendar that does.
  """
  @spec rebootstrap_due?(CalendarIntegrationSchema.t(), t()) :: boolean()
  def rebootstrap_due?(integration, feed) do
    DeltaSync.rebootstrap_due?(bootstrapped_at(integration, feed)) or
      precedence_changed?(integration, feed)
  end

  # A calendar added or dropped since changes nothing for the rows already
  # decided: its first read decides its own, and a dropped one hands its rows
  # over (`drop_unselected/1`).
  defp precedence_changed?(_integration, :default), do: false

  defp precedence_changed?(integration, {:calendar, id}) do
    case stored(integration, id) do
      %{"precedence" => %{} = then} ->
        now = FeedHoldings.ranks(integration)
        Enum.any?(then, fn {calendar, rank} -> Map.get(now, calendar, rank) != rank end)

      _unrecorded ->
        false
    end
  end

  @doc """
  Stores the delta link a bootstrap of the calendar feed `feed` ended with,
  and that it ran now. The default feed's is stored with its subscription
  (`Outlook.GraphSubscription.bootstrap_sync/2`).

  Stored only while the calendar is still selected, read from the row under
  the lock a change of selection takes (`CalendarSelectionQueries`): a feed
  deselected, and dropped (`drop_unselected/1`), during the read stays
  dropped, so that the calendar, once selected again, is read afresh and
  silently (`first_read?/2`) rather than from where this read left off. A
  deselection that comes after the write finds the feed to drop.
  """
  @spec store_bootstrap(CalendarIntegrationSchema.t(), {:calendar, String.t()}, String.t() | nil) ::
          :ok
  def store_bootstrap(integration, {:calendar, id} = feed, link) do
    _stored_or_skipped =
      CalendarSelectionQueries.with_locked_stored(integration.id, fn row ->
        if feed in calendar_feeds(row) do
          {:ok,
           CalendarIntegrationWebhookQueries.put_calendar_feed(row, id, %{
             "delta_link" => link,
             "bootstrapped_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
             "precedence" => FeedHoldings.ranks(row),
             "failed_at" => nil,
             "failures" => nil,
             "failing_since" => nil,
             "left_out_since" => nil
           })}
        else
          {:ok, :deselected}
        end
      end)

    :ok
  end

  @doc """
  When the bootstrap of the feed began that its calendar has yet to be swept
  after (`Outlook.FeedSweep`), or nil when no sweep is owed.
  """
  @spec unswept_since(CalendarIntegrationSchema.t(), t()) :: DateTime.t() | nil
  def unswept_since(integration, feed),
    do: stored_time(integration, calendar_id(integration, feed), "unswept_since")

  @doc """
  Records that a sweep is owed after the bootstrap begun at `read_at`, or with
  nil that none is any more. A calendar feed dropped meanwhile stays dropped.
  """
  @spec store_unswept(CalendarIntegrationSchema.t(), t(), DateTime.t() | nil) :: :ok
  def store_unswept(integration, feed, read_at) do
    CalendarIntegrationWebhookQueries.put_calendar_feed(
      integration,
      calendar_id(integration, feed),
      %{"unswept_since" => read_at && DateTime.to_iso8601(read_at)},
      existing_only: feed != :default
    )
  end

  @doc """
  Files the rows with `uids`, which a read of the feed just returned, under
  its calendar. For the default feed, every row still filed under
  `"primary"` too (`FeedCalendar.relabel/2`).
  """
  @spec relabel(CalendarIntegrationSchema.t(), t(), [String.t()]) :: non_neg_integer()
  def relabel(integration, :default, uids), do: FeedCalendar.relabel(integration, uids)

  def relabel(integration, {:calendar, id}, uids),
    do: ProviderCalendarLabelQueries.relabel(integration.id, id, uids, [])

  @doc """
  Which cached rows are the feed's, as the stubs it retries are scoped
  (`Outlook.OccurrenceStubs.unresolved/3`): a calendar feed's are the rows
  filed under its calendar, the default feed's every row but those.
  """
  @spec rows(CalendarIntegrationSchema.t(), t()) ::
          {:only, String.t()} | {:except, [String.t()]}
  def rows(integration, :default),
    do: {:except, Enum.map(calendar_feeds(integration), fn {:calendar, id} -> id end)}

  def rows(_integration, {:calendar, id}), do: {:only, id}

  @doc """
  Whether the calendar `calendar_id` of the integration is cached by a feed
  of its own: it has a stored delta link, and its last read did not fail.
  """
  @spec cached?(CalendarIntegrationSchema.t() | map(), String.t()) :: boolean()
  def cached?(integration, calendar_id) do
    case stored(integration, calendar_id) do
      %{"delta_link" => link} = entry when is_binary(link) -> is_nil(entry["failed_at"])
      _uncached -> false
    end
  end

  @doc """
  Whether the rows the calendar's feed cached are complete as of a time less
  than `hours` ago, although it is not `cached?/2` now: it was bootstrapped,
  and its reads began to fail since.
  """
  @spec cached_within?(CalendarIntegrationSchema.t() | map(), String.t(), pos_integer()) ::
          boolean()
  def cached_within?(integration, calendar_id, hours) do
    with %{"bootstrapped_at" => at} when is_binary(at) <- stored(integration, calendar_id),
         %DateTime{} = since <- stored_time(integration, calendar_id, "failing_since") do
      DateTime.diff(DateTime.utc_now(), since, :hour) < hours
    else
      _never_cached_or_unknown -> false
    end
  end

  @doc """
  Whether a sync read the calendar whole at some time after `at`, although
  its reads fail now: the first failure in a row follows a read that
  succeeded.
  """
  @spec cached_since?(CalendarIntegrationSchema.t() | map(), String.t(), DateTime.t()) ::
          boolean()
  def cached_since?(integration, calendar_id, at) do
    with %{"bootstrapped_at" => bootstrapped} when is_binary(bootstrapped) <-
           stored(integration, calendar_id),
         %DateTime{} = since <- stored_time(integration, calendar_id, "failing_since") do
      DateTime.after?(since, at)
    else
      _never_cached_or_unknown -> false
    end
  end

  @doc """
  Whether the published free/busy feed goes without the calendar, having been
  unable to read it (`mark_left_out/2`).
  """
  @spec left_out?(CalendarIntegrationSchema.t() | map(), String.t()) :: boolean()
  def left_out?(integration, calendar_id),
    do: is_binary(stored(integration, calendar_id)["left_out_since"])

  @doc """
  Records that the published free/busy feed goes without the calendar from now
  on, until a sync or a live read has read it (`mark_read/2`).
  """
  @spec mark_left_out(CalendarIntegrationSchema.t(), String.t()) :: :ok
  def mark_left_out(integration, calendar_id) do
    CalendarIntegrationWebhookQueries.put_calendar_feed(integration, calendar_id, %{
      "left_out_since" => DateTime.to_iso8601(DateTime.utc_now(:second))
    })
  end

  @doc "Records that the published free/busy feed has the calendar again."
  @spec mark_read(CalendarIntegrationSchema.t(), String.t()) :: :ok
  def mark_read(integration, calendar_id) do
    CalendarIntegrationWebhookQueries.put_calendar_feed(
      integration,
      calendar_id,
      %{"left_out_since" => nil},
      existing_only: true
    )
  end

  @doc """
  Forgets the feeds of the calendars no longer selected, and drops the rows
  they cached: the rows go first, so that a failure leaves the feed to be
  forgotten on the next run. A row of a meeting another selected feed holds
  a copy of is handed to that feed instead (`FeedHoldings.release/2`), and
  nothing is dropped when that fails, so the next run hands it over before
  any row goes. The rows are not deletions: no meeting is reconciled, and
  the organiser's choices on them stay, for the calendar may be selected
  again.
  """
  @spec drop_unselected(CalendarIntegrationSchema.t()) :: :ok | {:error, term()}
  def drop_unselected(%CalendarIntegrationSchema{} = integration) do
    # The default calendar's entry holds the copies its feed yielded.
    kept = Enum.map([:default | calendar_feeds(integration)], &calendar_id(integration, &1))

    case Map.keys(feeds(integration)) -- kept do
      [] -> :ok
      dropped -> drop(integration, dropped)
    end
  end

  defp drop(integration, calendar_ids) do
    with {:ok, _handed} <- FeedHoldings.release(integration, calendar_ids),
         {:ok, _count} <-
           IntegrationCacheQueries.replace_cached_rows(
             integration.id,
             {:calendars, calendar_ids},
             []
           ) do
      CalendarIntegrationWebhookQueries.drop_calendar_feeds(integration, calendar_ids)
      Sync.invalidate_cache_for_user(integration)
      SyncBroadcast.broadcast_cache_update(integration.user_id, [])
      :ok
    else
      {:error, reason} = error ->
        Logger.warning("Outlook calendar feeds could not be dropped",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  defp stored_time(integration, calendar_id, field) do
    with value when is_binary(value) <- stored(integration, calendar_id)[field],
         {:ok, at, _offset} <- DateTime.from_iso8601(value) do
      at
    else
      _unrecorded -> nil
    end
  end

  defp stored(integration, calendar_id), do: Map.get(feeds(integration), calendar_id)

  defp feeds(integration), do: Map.get(integration, :graph_calendar_feeds) || %{}
end
