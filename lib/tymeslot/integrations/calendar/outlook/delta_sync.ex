defmodule Tymeslot.Integrations.Calendar.Outlook.DeltaSync do
  @moduledoc """
  Outlook (Microsoft Graph) delta-link change tracking.

  Given one of an integration's feeds (`Outlook.CalendarFeed`) with a stored
  delta link, fetches the changes the Graph API has accumulated since that
  link was issued, applies the changes to the local cache (upserts changed
  events, deletes removed ones, reconciles bookings), persists the new delta
  link returned by the API, and broadcasts the cache update so connected
  dashboards refresh. A booking whose event was removed is left to
  `Outlook.MissingBookings`, which first looks for the event elsewhere.

  The bootstrap path (no delta link present yet) is handled by the sync
  cycle via `GraphSubscription.bootstrap_sync/2` — this module is the
  steady-state optimisation that lets us catch up between webhook
  deliveries without a full re-sync.
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Outlook.OccurrenceStubs
  alias Tymeslot.Integrations.Calendar.Outlook.Paging
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Calendar.Outlook.SeriesMaster
  alias Tymeslot.Integrations.Calendar.PushSilence
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Calendar.Tokens
  alias Tymeslot.Integrations.HealthCheck.ErrorAnalysis

  # A delta link tracks the fixed window of the bootstrap that issued it, so
  # each day it covers one day less of the future. Replacing it after a week
  # keeps the cache reaching (nearly) the full window ahead.
  @rebootstrap_after_seconds 7 * 24 * 60 * 60

  @doc """
  Whether a delta link issued by a bootstrap at `bootstrapped_at`
  (`CalendarFeed.bootstrapped_at/2`) is old enough to be replaced by a fresh
  bootstrap. Graph fixes a delta link's window at the bootstrap that issued
  it, so without one events further ahead than that window never reach the
  cache. A link with no recorded bootstrap time (written before it was
  recorded) is due at once.
  """
  @spec rebootstrap_due?(DateTime.t() | nil, DateTime.t()) :: boolean()
  def rebootstrap_due?(bootstrapped_at, now \\ DateTime.utc_now())
  def rebootstrap_due?(nil, _now), do: true

  def rebootstrap_due?(%DateTime{} = bootstrapped_at, now),
    do: DateTime.diff(now, bootstrapped_at) >= @rebootstrap_after_seconds

  @doc """
  Fetches and applies the Outlook delta changes of the integration's feed
  `feed`, which has a stored delta link: by default the default calendar's,
  `graph_delta_link`. Returns `:ok` on success, or `{:error, class}` on
  any failure (already logged with context).

  `{:error, :unauthorized}` means Graph refused the stored credentials, and
  `{:error, :oauth_client_rejected}` that Microsoft refused this deployment's
  own OAuth app, which says nothing about them. Any other class distinguishes a
  failure that may pass (`:transient`: a 5xx, a rate limit or no answer from
  Graph or from Microsoft's token endpoint, an open circuit, and any answer not
  known to be permanent, such as a 400, a redirect or a 200 that cannot be
  decoded) from one that needs somebody to act (`:hard`: a renewal of the access token refused, a failed
  local write). The caller decides what to do with a job that runs out of
  retries; only `:transient` is safe to abandon to the next scheduled sweep.

  The default feed's failure is logged here. Another calendar's is logged
  once a sync by the caller, so its error carries what went wrong as a third
  element, `{:error, class, answer}`: what Graph answered, or the local
  failure.
  """
  @spec fetch_and_apply(map(), CalendarFeed.t()) ::
          :ok
          | {:error, ErrorAnalysis.error_class() | :unauthorized | :oauth_client_rejected}
          | {:error, ErrorAnalysis.error_class() | :unauthorized | :oauth_client_rejected, term()}
  def fetch_and_apply(integration, feed \\ :default) do
    delta_link = CalendarFeed.link(integration, feed)

    if obsolete_delta_link?(delta_link) do
      # Older bootstraps wrote a `/me/events/delta` link whose `$deltatoken`
      # froze a ~30-day window at the moment of bootstrap and never widened.
      # Clearing the link forces the next sync to re-bootstrap via
      # `calendarView/delta`, whose window is fixed at ±365 days from that
      # bootstrap and renewed by `rebootstrap_due?/2`.
      Logger.info(
        "Outlook delta link uses obsolete /events/delta endpoint; clearing for re-bootstrap",
        calendar_integration_id: integration.id
      )

      CalendarFeed.store_link(integration, feed, nil)
      {:error, :transient}
    else
      do_fetch_and_apply(integration, feed, delta_link)
    end
  end

  @doc """
  The class of the failure `type` of a read of a feed, a delta or a bootstrap,
  or of the renewal of the access token it began with (`ApiResponse.token_refresh/1`).

  Microsoft's token endpoint being down or busy passes as Graph's own outage
  does. A renewal it refused, or one this deployment has no app credentials for,
  is `:hard`: `ErrorAnalysis` does not know those, and takes whatever it does not
  know to be permanent for passing.
  """
  @spec failure_class(atom()) :: ErrorAnalysis.error_class()
  def failure_class(type) when type in [:token_refresh_refused, :authentication_error], do: :hard
  def failure_class(type), do: ErrorAnalysis.classify_error(type)

  defp do_fetch_and_apply(integration, feed, delta_link) do
    api_module = Config.outlook_calendar_api_module()

    # Taken before the read, not after it: the events are stamped with it, and
    # reconciliation treats a Tymeslot calendar write that finished at or after
    # it as possibly missing from what was read (see
    # `Tymeslot.Meetings.ExternalCalendarChanges`). Stamped any later, a write
    # landing while the pages were still being fetched would go unnoticed.
    read_at = DateTime.utc_now(:microsecond)

    result =
      Tokens.with_access_token(integration, &api_module.refresh_token/1, fn token ->
        # Another calendar's failure is logged once, by the sync cycle.
        :outlook
        |> CalendarCircuitBreaker.with_breaker([quiet: feed != :default], fn ->
          Paging.delta_all(token, {:link, delta_link})
        end)
        |> mark_read_error()
      end)

    handle_fetch_result(result, {integration, feed}, read_at)
  end

  defp obsolete_delta_link?(nil), do: false
  defp obsolete_delta_link?(url) when is_binary(url), do: String.contains?(url, "/events/delta")

  defp handle_fetch_result({:ok, {:ok, events, new_delta_link}}, {integration, feed}, read_at) do
    # The subscription watches the default calendar alone.
    if feed == :default,
      do: PushSilence.observe(integration, Enum.map(events, & &1["lastModifiedDateTime"]))

    apply_delta({integration, feed}, events, new_delta_link, read_at)
  end

  # The breaker answers {:error, :circuit_open} when it is open, and passes the
  # errors of the function it wraps through as they are, never wrapped in {:ok}.
  defp handle_fetch_result({:error, :circuit_open}, {integration, feed}, _read_at) do
    warn(feed, "Outlook circuit breaker open during delta sync",
      calendar_integration_id: integration.id
    )

    failed(feed, :transient, {:error, :circuit_open})
  end

  defp handle_fetch_result(
         {:error, :delta_link_expired, {:delta_read, _message}},
         {integration, feed},
         _read_at
       ) do
    warn(feed, "Outlook delta link expired (410); clearing stored link for re-bootstrap",
      calendar_integration_id: integration.id
    )

    CalendarFeed.store_link(integration, feed, nil)
    {:error, :transient}
  end

  # Graph refused the stored credentials: only the owner can fix that, so it
  # is told apart from every other hard failure and the caller flags the
  # integration for reconnection rather than retrying.
  defp handle_fetch_result({:error, :unauthorized}, {integration, feed}, read_at),
    do:
      handle_fetch_result(
        {:error, :unauthorized, {:delta_read, nil}},
        {integration, feed},
        read_at
      )

  defp handle_fetch_result(
         {:error, :unauthorized, {:delta_read, message}},
         {integration, feed},
         _read_at
       ) do
    warn(feed, "Outlook delta fetch unauthorised", calendar_integration_id: integration.id)

    failed(feed, :unauthorized, {:error, :unauthorized, message})
  end

  # The same refusal from the token refresh `Tokens.with_access_token/4`
  # runs first: a revoked refresh token. Retrying cannot bring it back, so it
  # is flagged like the fetch's own 401 rather than retried as a hard failure.
  defp handle_fetch_result(
         {:error, :unauthorized, _message} = refused,
         {integration, feed},
         _read_at
       ) do
    warn(feed, "Outlook token refresh unauthorised during delta sync",
      calendar_integration_id: integration.id
    )

    failed(feed, :unauthorized, refused)
  end

  defp handle_fetch_result(
         {:error, :oauth_client_rejected, _message} = refused,
         {integration, feed},
         _read_at
       ) do
    warn(feed, "Microsoft refused the OAuth app during delta sync",
      calendar_integration_id: integration.id
    )

    failed(feed, :oauth_client_rejected, refused)
  end

  defp handle_fetch_result(
         {:error, type, {:delta_read, message}},
         {integration, feed},
         _read_at
       ) do
    fetch_error = {:error, type, message}

    warn(feed, "Outlook delta fetch failed",
      calendar_integration_id: integration.id,
      error: format_error(fetch_error)
    )

    failed(feed, failure_class(type), fetch_error)
  end

  defp handle_fetch_result({:error, reason} = fetch_error, {integration, feed}, _read_at) do
    warn(feed, "Outlook delta fetch failed",
      calendar_integration_id: integration.id,
      error: format_error(fetch_error)
    )

    failed(feed, ErrorAnalysis.classify_error(reason), fetch_error)
  end

  defp handle_fetch_result(
         {:error, type, _message} = refresh_error,
         {integration, feed},
         _read_at
       ) do
    warn(feed, "Outlook token refresh failed",
      calendar_integration_id: integration.id,
      error: format_error(refresh_error)
    )

    failed(feed, failure_class(type), refresh_error)
  end

  defp apply_delta({integration, feed}, events, new_delta_link, read_at) do
    {removed, changed} = Enum.split_with(events, &Map.has_key?(&1, "@removed"))

    {calendar_events, master_reads} =
      read_changed({integration, feed}, changed, Enum.map(events, & &1["id"]), read_at)

    # Writes through `Sync.upsert_cache/2` rather than straight to the queries
    # module so this path gets ownership flagging like every other. A booking
    # Tymeslot wrote to an Outlook calendar carries a bare UUID uid, which the
    # payload-level `tymeslot_origin?/1` check cannot recognise, so without
    # this the delta sweep cached every one of them as server-owned. Only the
    # copies whose rows this feed stands for are written (`FeedHoldings`).
    #
    # The link is stored last, since the delta reports a removal only once:
    # one that failed to apply, or whose booking could not be handed to
    # `Outlook.MissingBookings`, has to be read again.
    with {:ok, removed_uids} <- remove(integration, feed, removal_refs(removed)),
         :ok <- refresh_series_rules(integration, calendar_events, master_reads),
         {:ok, written} <- FeedHoldings.write(integration, feed, calendar_events),
         :ok <- reconcile_and_announce(integration, written, removed_uids),
         :ok <- persist_delta_link({integration, feed}, new_delta_link) do
      :ok
    else
      {:error, reason} ->
        warn(feed, "Outlook delta upsert/persist failed during fallback sweep",
          calendar_integration_id: integration.id,
          error: reason
        )

        # Ours, not the remote's: a failed local write does not heal by waiting
        # for the next sweep, so it stays alertable.
        failed(feed, :hard, {:error, reason})
    end
  end

  defp refresh_series_rules(integration, calendar_events, master_reads) do
    SeriesRules.refresh(integration.id, calendar_events, SeriesMaster.reader(integration),
      changed: true,
      already_read: master_reads
    )
  end

  # The changed events as this feed's calendar holds them, with the stubs an
  # earlier sweep of this feed could not complete tried again: the delta
  # will not list them again until their series changes. Not the ones this
  # delta lists or removes (`listed`), which it supersedes.
  defp read_changed({integration, feed}, changed, listed, read_at) do
    calendar_id = CalendarFeed.calendar_id(integration, feed)
    retry = OccurrenceStubs.unresolved(integration, CalendarFeed.rows(integration, feed), listed)
    build_calendar_events(changed, retry, {integration, calendar_id}, read_at)
  end

  # The post-commit work the webhook path gets through
  # `Sync.persist_normalised_events/2`: fresh availability, the cache
  # broadcast, and the reconciliation of every linked meeting whose time
  # moved. The reconciliation is needed because a broadcast alone would leave
  # a booking moved in Outlook unnoticed whenever this sweep sees the change
  # first, which for an integration without a Graph subscription is every time.
  #
  # It runs before the delta link is persisted: a crash in it, or a new end it
  # could not give a booking, leaves the link where it was, so the next sweep
  # receives the same changes again and re-applies them (the cache upsert and
  # the reconciliation are idempotent) rather than skipping the reconciliation
  # for good.
  #
  # The written rows are already filed under the feed's calendar
  # (`FeedHoldings.write/4`), so the grids the broadcast refreshes read them
  # where they belong.
  defp reconcile_and_announce(integration, calendar_events, removed_uids) do
    followed = Sync.post_commit_reconciliation(integration, calendar_events)
    announce_removed(integration, removed_uids)
    followed
  end

  # A removal frees time whether or not a row stood for it: the booking page
  # reads the calendars live, and its availability is cached too.
  defp remove(integration, feed, refs) do
    with {:ok, []} <- FeedHoldings.remove(integration, feed, refs),
         do: {:ok, Enum.map(refs, &(&1.uid || &1.provider_event_id))}
  end

  defp removal_refs(removed) do
    for event <- removed,
        event["iCalUId"] || event["id"],
        do: %{provider_event_id: event["id"], uid: event["iCalUId"]}
  end

  # The freed times have to reach availability and the open grids.
  defp announce_removed(_integration, []), do: :ok

  defp announce_removed(integration, removed_uids) do
    Sync.invalidate_cache_for_user(integration)
    SyncBroadcast.broadcast_cache_update(integration.user_id, removed_uids)
  end

  # Another calendar's feed is logged once per sync, by the sync cycle, with
  # the outcome this module answers.
  defp warn(:default, message, metadata), do: Logger.warning(message, metadata)
  defp warn(_feed, _message, _metadata), do: :ok

  defp failed(:default, class, _answer), do: {:error, class}
  defp failed(_feed, class, answer), do: {:error, class, answer}

  # The read's own errors are told apart from the token refresh's, which have
  # the same {:error, type, message} shape and reach the caller unmarked. The
  # breaker sees them before they are marked, as every Graph client reports
  # them, since that is the shape it classifies and describes.
  defp mark_read_error({:error, type, message}), do: {:error, type, {:delta_read, message}}
  defp mark_read_error(result), do: result

  defp build_calendar_events(events, retry, {integration, calendar_id}, read_at) do
    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: calendar_id,
      synced_at: read_at
    }

    {completed, master_reads} =
      OccurrenceStubs.complete(events, integration, calendar_id, retry)

    {:ok, calendar_events} = OutlookProvider.normalise_events(completed, context)

    {calendar_events, master_reads}
  end

  defp persist_delta_link(_integration_and_feed, nil), do: :ok

  defp persist_delta_link({integration, feed}, new_delta_link) do
    case CalendarFeed.store_link(integration, feed, new_delta_link) do
      :ok ->
        :ok

      {:error, changeset} ->
        Logger.warning("Failed to persist Outlook delta link in fallback sweep",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )

        {:error, :delta_link_persistence_failed}
    end
  end

  # Normalises both 2-tuple (`{:error, reason}`) and 3-tuple
  # (`{:error, type, reason}` — the `api_error()` shape returned by the
  # Outlook/Graph client) error shapes into a single printable string.
  defp format_error({:error, type, reason}) when is_atom(type),
    do: "#{type}: #{LogFormat.reason(reason)}"

  defp format_error({:error, reason}), do: LogFormat.reason(reason)

  defp format_error(other), do: LogFormat.reason(other)
end
