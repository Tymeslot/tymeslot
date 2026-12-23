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
  ahead as a booking can fall (`expansion_range/1`).

  This is the only place the feed URL is fetched. The provider's own read
  path serves this cache, so the freshness of every availability check is
  bounded by how often a refresh runs rather than by the publisher's
  response time. See `Tymeslot.Integrations.Calendar.Ics.Provider` for why.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Ics.FeedValidators
  alias Tymeslot.Integrations.Calendar.Ics.Provider
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias Tymeslot.Validation.Constraints

  @calendar_id "subscription"

  # The last moment an iCalendar date can name.
  @end_of_time ~U[9999-12-31 23:59:59Z]

  # Covers the rest of the last bookable day, and the day an unchanged feed may
  # go without its recurring events being expanded again (`FeedValidators`).
  @spare_days 2

  @doc """
  Refreshes the subscription `integration` from its feed. `full: true` reads
  the feed in full even when it has not changed, for a refresh the owner asked
  for.

  Returns `:ok`, or `{:error, reason}`: `:unauthorised` for a feed URL the
  publisher revoked, `:missing_url` for a subscription with none stored,
  `:empty_feed_with_populated_cache` for an empty feed refused over a
  populated cache, or a fetch or write failure. Nothing is recorded against
  the integration on a failure: what a failure means is the caller's.
  """
  @spec run(CalendarIntegrationSchema.t(), keyword()) :: :ok | {:error, term()}
  def run(%CalendarIntegrationSchema{} = integration, opts \\ []) do
    url = feed_url(integration)
    range = cached_range()
    last_read = if opts[:full], do: nil, else: last_read(integration, url, range)

    case Provider.fetch_feed_if_changed(url, integration, last_read) do
      {:ok, raw_events, validator} ->
        with :ok <- refresh_cache(integration, raw_events, range),
             do: FeedValidators.record(integration.id, url, validator)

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

  # As far ahead as a booking can fall: the last session of a series whose
  # first one is booked as late as a host may allow.
  defp expansion_range({range_start, _range_end}) do
    _first..latest_first_session//_step = Constraints.advance_booking_days_range()
    days_ahead = latest_first_session + SeriesSettings.span_days() + @spare_days
    {range_start, DateTime.add(Clock.utc_now(), days_ahead, :day)}
  end

  # An unchanged feed says nothing about the cache, whose rows can go without
  # it: `CalendarCachePruneWorker` empties a deactivated subscription's. With
  # none left the feed is read in full, whatever it looked like last time.
  defp last_read(_integration, nil, _range), do: nil

  defp last_read(integration, url, {range_start, range_end}) do
    if CalendarEventQueries.any_in_range?(
         integration.id,
         EventRole.both(),
         range_start,
         range_end
       ),
       do: FeedValidators.last_read(integration.id, url)
  end

  defp refresh_cache(integration, raw_events, range) do
    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: @calendar_id,
      synced_at: DateTime.utc_now(),
      expansion_range: expansion_range(range)
    }

    {:ok, events} = Provider.normalise_events(raw_events, context)

    # Every row a feed writes is `both`: a feed has no busy-only read and,
    # being read-only, no locally deleted rows, so the guard counts exactly
    # the rows this refresh would replace. It judges the whole feed, before the
    # range is applied: a feed left with only old events is not an empty one.
    case Sync.refuse_empty_over_populated(integration, EventRole.both(), events, range) do
      :ok -> write_cache(integration, Enum.filter(events, &CalendarEvent.overlaps?(&1, range)))
      {:error, _reason} = error -> error
    end
  end

  defp write_cache(integration, events) do
    attrs = Enum.map(events, &ProviderCalendarEventSchema.from_calendar_event/1)

    case IntegrationCacheQueries.replace_cached_rows(integration.id, :all, attrs) do
      {:ok, count} ->
        # Deliberately not `Sync.post_commit_reconciliation/2`: that also
        # rewrites linked meetings whose times moved externally, which a
        # read-only mirror of someone else's calendar has no business doing.
        # The cache invalidation and grid broadcast are still wanted.
        Sync.invalidate_cache_for_user(integration)
        SyncBroadcast.broadcast_cache_update(integration.user_id, Enum.map(events, & &1.uid))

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
