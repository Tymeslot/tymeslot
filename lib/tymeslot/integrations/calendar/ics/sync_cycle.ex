defmodule Tymeslot.Integrations.Calendar.Ics.SyncCycle do
  @moduledoc """
  One refresh of a subscribed calendar feed into the local event cache, with
  no knowledge of the job running it.

  A published feed has no delta mechanism: no sync token, no CTag, no
  per-event ETags worth trusting. A run therefore reads the whole file
  and replaces the integration's cached events in one transaction
  (`IntegrationCacheQueries.replace_cached_rows/4`), which is
  also what makes deletions visible: an event that has vanished from the
  feed simply isn't in the replacement set. A run that finds the feed as the
  last full read left it (`FeedValidators`) is a successful sync that parses
  and writes nothing.

  The cache holds every event that had not ended before `Sync.window/1`
  begins. An older one would be deleted by `CalendarCachePruneWorker` every
  night only for the next run to write it back. Nothing is left out for being
  far ahead: this cache is the only thing that makes a feed's events block,
  and a booking series reaches past the end of that window. A recurring event
  has no end to keep everything up to, so its occurrences are cached as far
  ahead as a booking can fall (`Sync.booking_window/1`).

  An event that names no zone takes the zone the feed states for itself, and
  the owner's when it states none (`ICalNormaliser.FloatingTimes`).

  This is the only place the feed URL is fetched. The provider's own read
  path serves this cache, so the freshness of every availability check is
  bounded by how often a refresh runs rather than by the publisher's
  response time. See `Tymeslot.Integrations.Calendar.Ics.Provider` for why.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.FloatingTimes
  alias Tymeslot.Integrations.Calendar.Ics.Feed
  alias Tymeslot.Integrations.Calendar.Ics.FeedValidators
  alias Tymeslot.Integrations.Calendar.Ics.Provider
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.InvalidEventReport
  alias Tymeslot.Integrations.Calendar.LargeReads
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Profiles

  @calendar_id "subscription"

  # What reading one feed may hold in memory, a backstop for whatever the limits
  # on a feed's size, lines, dates and occurrences let through. An ordinary feed
  # at the 10 MB limit needs about 250 MB, and one of the shortest events there
  # are, or with as many occurrences as it may have, about half of this.
  @max_heap_bytes 2_147_483_648

  # How long one run may take, the fetch and the wait for other large calendars
  # included. A sync holds a slot of the queue that also writes bookings to
  # calendars. Those two are bounded at three minutes, and reading and writing
  # the largest feed accepted takes well under one.
  @max_run_ms :timer.minutes(10)

  # The last moment an iCalendar date can name.
  @end_of_time ~U[9999-12-31 23:59:59Z]

  @doc """
  Refreshes the subscription `integration` from its feed. `full: true` reads
  the feed in full even when it has not changed, for a refresh the owner asked
  for.

  Returns `:ok`, or `{:error, reason}`: `:unauthorised` for a feed URL the
  publisher revoked, `:missing_url` for a subscription with none stored,
  `:empty_feed_with_populated_cache` for an empty feed refused over a
  populated cache, `:too_large` for one that would take more memory, or make more
  events, than a feed may, `:took_too_long` for a run stopped at its time limit,
  `:busy` for a large one whose turn to be read did not come (`LargeReads`), or a
  fetch or write failure. Nothing is recorded against the integration on a
  failure: what a failure means is the caller's.
  """
  @spec run(CalendarIntegrationSchema.t(), keyword()) :: :ok | {:error, term()}
  def run(%CalendarIntegrationSchema{} = integration, opts \\ []) do
    # Events skipped as invalid are collected by process, so by the task's.
    refresh = fn -> InvalidEventReport.collect(fn -> refresh(integration, opts) end) end

    limits = [timeout: max_run_ms()]

    case Tasks.run_within_heap(Tymeslot.TaskSupervisor, max_heap_bytes(), refresh, limits) do
      {:ok, result} ->
        result

      {:error, limit} ->
        Logger.warning("Calendar feed refresh stopped at its limit",
          calendar_integration_id: integration.id,
          reason: limit
        )

        {:error, if(limit == :timeout, do: :took_too_long, else: :too_large)}
    end
  end

  defp max_run_ms, do: AppEnv.get_env(:tymeslot, :ics_feed_max_run_ms, @max_run_ms)

  defp max_heap_bytes,
    do: AppEnv.get_env(:tymeslot, :ics_feed_max_heap_bytes, @max_heap_bytes)

  defp refresh(integration, opts) do
    url = feed_url(integration)
    zone = Profiles.get_user_timezone(integration.user_id)
    range = cached_range()
    last_read = if opts[:full], do: nil, else: last_read(integration, {url, zone}, range)

    case Provider.fetch_feed_if_changed(url, integration, last_read) do
      {:ok, document, validator} ->
        read = fn -> refresh_cache(integration, document, zone, range) end

        with :ok <- UnreadEvents.tracking(integration, @calendar_id, :full, read),
             do: FeedValidators.record(integration.id, {url, zone}, validator)

      :not_modified ->
        mark_synced(integration, :debug, "Calendar subscription unchanged")

      {:error, _reason} = error ->
        error
    end
  end

  defp cached_range do
    {range_start, _range_end} = Sync.window()
    {range_start, @end_of_time}
  end

  # An unchanged feed says nothing about the cache, whose rows can go without
  # it: `CalendarCachePruneWorker` deletes those that are over. With none left
  # in the range the feed is read in full, whatever it looked like last time.
  defp last_read(_integration, {nil, _zone}, _range), do: nil

  defp last_read(integration, source, {range_start, range_end}) do
    if CalendarEventQueries.any_in_range?(
         integration.id,
         EventRole.both(),
         range_start,
         range_end
       ),
       do: FeedValidators.last_read(integration.id, source)
  end

  # Every row a feed writes is `both`: a feed has no busy-only read and,
  # being read-only, no locally deleted rows, so the guard counts exactly
  # the rows this refresh would replace. It judges the whole feed, before the
  # range is applied: a feed left with only old events is not an empty one.
  defp refresh_cache(integration, document, zone, range) do
    read = fn -> read(integration, document, zone, range) end

    with {:ok, any_event, rows, unread, renamed} <- LargeReads.run(document.body, read),
         :ok <- Sync.refuse_empty_over_populated(integration, EventRole.both(), any_event, range),
         :ok <- FormerUidQueries.take_over(integration.id, renamed) do
      write_cache(integration, rows, unread)
    end
  end

  # The rows of the feed, one of its events or none, the UIDs of those that could
  # not be read, and the uids some of the rows may be cached under. Everything
  # else the feed was read into is given up here, before the rows are written.
  defp read(integration, document, zone, range) do
    made_uids = FormerUidQueries.cached_from(integration.id, Feed.made_uid_prefix())

    with {:ok, raw_events, skipped} <- Feed.parse(document, made_uids) do
      UnreadEvents.unparsed(:ics_url, skipped)
      unread = unread_uids(skipped, raw_events)

      LargeReads.run(raw_events, fn ->
        raw_events = FloatingTimes.anchor_feed(raw_events, zone)

        with {:ok, events} <- normalise(integration, raw_events) do
          rows =
            for event <- events,
                CalendarEvent.overlaps?(event, range),
                do: ProviderCalendarEventSchema.from_calendar_event(event)

          {:ok, Enum.take(events, 1), rows, unread, FormerUidQueries.claims(events)}
        end
      end)
    end
  end

  # An event that could be read before keeps the times it had then: they are
  # the best guess at the ones it has now. Not a series of which one changed
  # date alone could not be read, as the rest of it answers for its rows; a
  # changed date that was read answers for no date but its own. An event given a
  # UID of its own answers for the one it was published under.
  defp unread_uids(skipped, raw_events) do
    unread = for %{uid: uid} when is_binary(uid) <- skipped, uniq: true, do: uid

    if unread == [],
      do: [],
      else: unread -- read_uids(raw_events)
  end

  defp read_uids(raw_events) do
    for raw <- raw_events,
        not Expansion.override?(raw),
        uid <- [raw.uid, raw[:_former_uid]],
        do: uid
  end

  defp normalise(integration, raw_events) do
    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: @calendar_id,
      synced_at: DateTime.utc_now(),
      expansion_range: Sync.booking_window()
    }

    Provider.normalise_events(raw_events, context)
  end

  defp write_cache(integration, rows, unread) do
    case IntegrationCacheQueries.replace_cached_rows(integration.id, :all, rows, unread: unread) do
      {:ok, count} ->
        # Deliberately not `Sync.post_commit_reconciliation/2`: that also
        # rewrites linked meetings whose times moved externally, which a
        # read-only mirror of someone else's calendar has no business doing.
        # The cache invalidation and grid broadcast are still wanted.
        Sync.invalidate_cache_for_user(integration)
        SyncBroadcast.broadcast_cache_update(integration.user_id, Enum.map(rows, & &1.uid))

        mark_synced(
          integration,
          LogLevel.for_counts(count),
          "Calendar subscription refreshed",
          event_count: count
        )

      {:error, _reason} = error ->
        error
    end
  rescue
    error -> {:error, error}
  end

  # Every run accounts for the whole feed, read again or found unchanged, so
  # `last_full_sync_at` moves with the per-cycle marker rather than lagging
  # behind it. Clearing `sync_error` and `needs_reauth` belongs to every
  # provider's successful cycle alike, so `SyncHealth.record_outcome/2` owns
  # that at the job boundary.
  defp mark_synced(integration, level, message, metadata \\ []) do
    now = DateTime.utc_now(:second)

    attrs = %{
      last_external_sync_at: now,
      last_full_sync_at: now
    }

    case CalendarIntegrationQueries.update_sync_state(integration, attrs) do
      {:ok, _updated} ->
        Logger.log(level, message, [calendar_integration_id: integration.id] ++ metadata)

      {:error, changeset} ->
        Logger.warning("Failed to persist calendar subscription sync state",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )
    end

    SyncBroadcast.broadcast_sync_complete(integration.user_id, integration.id)
    :ok
  end

  defp feed_url(%{subscription_url: url}) when is_binary(url), do: url
  defp feed_url(_integration), do: nil
end
