defmodule Tymeslot.Integrations.Calendar.Outlook.GraphSubscription do
  @moduledoc """
  Manages Microsoft Graph change-notification subscriptions and initial delta
  bootstraps for Outlook Calendar integrations.

  Two independent concerns live here:

  - `bootstrap_sync/2` — paginated `calendarView/delta` call that populates the
    cache and seeds a feed's delta link (`Outlook.CalendarFeed`): the default
    calendar's `graph_delta_link`, or another calendar's own. Has **no
    webhook dependency**: it's plain HTTP and works on every deployment,
    self-hosted or managed.
  - `register/1` — creates a Graph push subscription so changes are pushed to
    our webhook. Requires `:webhook_base_url` because the subscription payload
    needs a `notificationUrl`. Deployments without a public webhook address
    still sync correctly via the fallback sweep polling `bootstrap_sync`.

  ## Why `calendarView/delta` and not `events/delta`

  `/me/events/delta` accepts no date parameters and freezes the initial window
  Graph picks (about 30 days from bootstrap) into the returned `$deltatoken`
  forever — events outside that window never surface, no matter how far in the
  future the calendar moves. `/me/calendarView/delta` accepts explicit
  `startDateTime`/`endDateTime` parameters and tracks changes to occurrences
  within the requested window, which matches what the rest of the codebase
  reads for the dashboard and booking flows.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.HTTP
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Outlook.OccurrenceStubs
  alias Tymeslot.Integrations.Calendar.Outlook.Paging
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Calendar.Outlook.SeriesMaster
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.Tokens
  alias Tymeslot.Meetings.ExternalCalendar

  @doc """
  Fetches the initial `calendarView/delta` snapshot of the integration's feed
  `feed` (by default the default calendar's), normalises and persists the
  events to the cache under the feed's calendar, and stores the returned
  delta link so subsequent sweeps can fetch incremental changes.

  Answers the integration, updated for the default feed.

  Works on every deployment — no webhook URL required.
  """
  @spec bootstrap_sync(CalendarIntegrationSchema.t(), CalendarFeed.t()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, term()}
          | CalendarAPI.api_error()
  def bootstrap_sync(%CalendarIntegrationSchema{} = integration, feed \\ :default) do
    calendar_id = CalendarFeed.calendar_id(integration, feed)

    Tokens.with_access_token(integration, &CalendarAPI.refresh_token/1, fn token ->
      # Taken before the read; see the note in `DeltaSync.do_fetch_and_apply/3`.
      read_at = DateTime.utc_now(:microsecond)

      with {:ok, {events, delta_link}} <-
             fetch_initial_delta(token, feed),
           {:ok, calendar_events, master_reads} <-
             normalise_delta_events(events, {integration, calendar_id}, read_at),
           :ok <-
             SeriesRules.refresh(
               integration.id,
               calendar_events,
               SeriesMaster.reader(integration),
               already_read: master_reads
             ),
           # Only the copies whose rows this feed stands for; see the note in
           # `DeltaSync.apply_delta/4`.
           {:ok, written} <-
             FeedHoldings.write(integration, feed, calendar_events, replace: true) do
        record_found(integration, events, calendar_events)

        # Before the link is stored, so that a crash or a failure here leaves
        # the next sweep to bootstrap again. The window the new link tracks
        # starts now, which is what `DeltaSync.rebootstrap_due?/2` measures
        # its age from.
        with :ok <- reconcile(integration, feed, written),
             do: store_bootstrap(integration, feed, delta_link)
      end
    end)
  end

  # What `Outlook.FeedSweep` goes by: the bookings whose event stands, and the
  # rows of events that were returned but could not be normalised.
  defp record_found(integration, events, calendar_events) do
    found = Enum.map(calendar_events, & &1.provider_event_id)

    ExternalCalendar.record_events_found(integration.id, found)

    ProviderCalendarSweepQueries.keep(
      integration.id,
      for(%{"id" => id} <- events, do: id) -- found
    )
  end

  # A re-bootstrap (after a 410 or an obsolete delta link) is the only pass
  # that sees a change made while no link was tracking: the new link reports
  # only what changes after it. So the snapshot is reconciled like a delta.
  # A calendar's first read instead takes what it finds as the meetings'
  # starting point (`CalendarFeed.first_read?/2`): what it would find changed
  # may have changed long ago, while nothing read the calendar, and every
  # later read, delta or snapshot, measures against what it accepted.
  defp reconcile(integration, feed, calendar_events) do
    if CalendarFeed.first_read?(integration, feed),
      do: Sync.accept_calendar_timing(integration, calendar_events),
      else: Sync.post_commit_reconciliation(integration, calendar_events)
  end

  defp store_bootstrap(integration, :default, delta_link) do
    persist_subscription(integration, %{
      graph_delta_link: delta_link,
      last_full_sync_at: DateTime.utc_now(:second)
    })
  end

  defp store_bootstrap(integration, feed, delta_link) do
    :ok = CalendarFeed.store_bootstrap(integration, feed, delta_link)
    {:ok, integration}
  end

  @doc """
  Makes sure the integration has a live Microsoft Graph push subscription and
  persists its id, expiry and client state. Requires `:webhook_base_url`.

  An integration that already stores a subscription has that subscription
  renewed in place (`PATCH /subscriptions/{id}`), which is how Graph expects a
  subscription to be kept alive. A new one is created only when there is none
  stored, or Graph answers that the stored one no longer exists.

  Renewing in place is what keeps this safe to repeat: a job re-run after a
  lost acknowledgement (a lifeline rescue) only extends the same subscription
  again, instead of leaving a second one pushing to us until it expires, up
  to two days later.

  What remains is the create path itself: if the process stops after Graph
  accepted the new subscription and before its id was stored, the next run
  cannot know about it and creates another. The stray one expires on its own
  within two days, and nothing is delivered for it, since incoming
  notifications are matched to an integration by the stored subscription id.

  Does **not** touch `graph_delta_link` — that's `bootstrap_sync/2`'s job.
  """
  @spec register(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :webhook_base_url_not_configured}
          | {:error, term()}
          | CalendarAPI.api_error()
  def register(%CalendarIntegrationSchema{} = integration) do
    case AppEnv.get_env(:tymeslot, :webhook_base_url) do
      nil ->
        {:error, :webhook_base_url_not_configured}

      webhook_base_url ->
        do_register(integration, webhook_base_url)
    end
  end

  @doc """
  Deletes the integration's stored Graph subscription, so that Graph stops
  sending change notifications for it. Used when the integration is
  disconnected.

  Best-effort: always returns `:ok`. A subscription Graph no longer knows
  (404) is already gone; any other failure is logged, and the subscription
  then runs until it expires, within two days.
  """
  @spec unregister(CalendarIntegrationSchema.t()) :: :ok
  def unregister(%CalendarIntegrationSchema{graph_subscription_id: subscription_id} = integration)
      when is_binary(subscription_id) do
    integration
    |> Tokens.with_access_token(&CalendarAPI.refresh_token/1, fn token ->
      CalendarCircuitBreaker.call(:outlook, fn ->
        CalendarAPI.make_request(
          :delete,
          "/subscriptions/#{HTTP.segment(subscription_id)}",
          token,
          %{},
          http_options: HTTP.push_stop_http_options()
        )
      end)
    end)
    |> unwrap_breaker_result()
    |> log_unregister_result(integration)
  end

  def unregister(%CalendarIntegrationSchema{}), do: :ok

  defp log_unregister_result({:ok, _response}, _integration), do: :ok
  defp log_unregister_result({:error, :not_found, _message}, _integration), do: :ok

  defp log_unregister_result(error, integration) do
    Logger.warning("Failed to delete Graph subscription; it will run until it expires",
      calendar_integration_id: integration.id,
      error: LogFormat.reason(error)
    )

    :ok
  end

  # Private helpers

  # Every Graph call below goes through `CalendarCircuitBreaker.call/2`, whose
  # result comes in these shapes:
  #
  #   * `{:ok, result}` — a success. The breaker passes `{:ok, _}` returns
  #     through untouched and wraps any other non-error shape in `{:ok, _}`, so
  #     `Paging.delta_all/2`'s 3-tuple success arrives as
  #     `{:ok, {:ok, events, link}}`.
  #   * `{:error, type, message}` — a `CalendarAPI` error (an HTTP error status
  #     or a transport failure), passed through unwrapped. Older breaker
  #     versions wrapped it as `{:ok, {:error, type, message}}`;
  #     `unwrap_breaker_result/1` folds that form into this one.
  #   * `{:error, :circuit_open}` — the breaker refused the call.
  #   * `{:error, reason}` — any other failure: `:breaker_not_found`, an
  #     exception the breaker rescued (`{:error, %RuntimeError{}}`).
  #
  # Every error shape must fall through to the caller as it is: matching only
  # the ones expected turns the rest into a `CaseClauseError` that crashes it.

  defp do_register(integration, webhook_base_url) do
    Tokens.with_access_token(integration, &CalendarAPI.refresh_token/1, fn token ->
      case renew_stored_subscription(token, integration, webhook_base_url) do
        {:ok, subscription_attrs} ->
          persist_subscription(integration, subscription_attrs)

        :none ->
          create_and_persist(token, integration, webhook_base_url)

        error ->
          error
      end
    end)
  end

  # A stored subscription is only renewable together with the client state it
  # was created with: Graph keeps sending that value, and notifications are
  # verified against the stored copy. Without one there is nothing to renew.
  defp renew_stored_subscription(
         token,
         %CalendarIntegrationSchema{
           graph_subscription_id: subscription_id,
           graph_client_state: client_state
         } = integration,
         webhook_base_url
       )
       when is_binary(subscription_id) and is_binary(client_state) do
    body = %{
      "expirationDateTime" => subscription_expiration(),
      "notificationUrl" => notification_url(webhook_base_url)
    }

    result =
      CalendarCircuitBreaker.call(:outlook, fn ->
        CalendarAPI.make_request_with_body(
          :patch,
          "/subscriptions/#{HTTP.segment(subscription_id)}",
          token,
          body
        )
      end)

    case unwrap_breaker_result(result) do
      {:ok, response} when is_map(response) ->
        {:ok, %{graph_subscription_expires_at: expires_at(response)}}

      # Expired, or removed by Graph (the `subscriptionRemoved` lifecycle
      # event): it can no longer be renewed, so a new one is needed.
      {:error, :not_found, _message} ->
        Logger.info("Stored Graph subscription no longer exists; creating a new one",
          calendar_integration_id: integration.id
        )

        :none

      error ->
        error
    end
  end

  defp renew_stored_subscription(_token, _integration, _webhook_base_url), do: :none

  # See the note above `do_register/2`: both forms of an API error mean the same.
  defp unwrap_breaker_result({:ok, {:error, _type, _message} = error}), do: error
  defp unwrap_breaker_result(result), do: result

  defp create_and_persist(token, integration, webhook_base_url) do
    client_state = Base.url_encode64(:crypto.strong_rand_bytes(32))

    with {:ok, subscription_attrs} <-
           create_subscription(token, client_state, subscription_expiration(), webhook_base_url) do
      persist_subscription(
        integration,
        Map.put(subscription_attrs, :graph_client_state, client_state)
      )
    end
  end

  defp subscription_expiration do
    DateTime.utc_now()
    |> DateTime.add(2 * 24 * 3600, :second)
    |> DateTime.to_iso8601()
  end

  defp notification_url(webhook_base_url), do: "#{webhook_base_url}/webhooks/outlook-calendar"

  defp expires_at(response), do: parse_iso8601_datetime(response["expirationDateTime"])

  defp normalise_delta_events(events, {integration, calendar_id}, read_at) do
    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: calendar_id,
      synced_at: read_at
    }

    {completed, master_reads} = OccurrenceStubs.complete(events, integration, calendar_id)

    with {:ok, calendar_events} <- OutlookProvider.normalise_events(completed, context) do
      {:ok, calendar_events, master_reads}
    end
  end

  defp create_subscription(token, client_state, expiration, webhook_base_url) do
    body = %{
      "changeType" => "created,updated,deleted",
      "notificationUrl" => notification_url(webhook_base_url),
      "lifecycleNotificationUrl" => "#{webhook_base_url}/webhooks/outlook-lifecycle",
      "resource" => "me/events",
      "expirationDateTime" => expiration,
      "clientState" => client_state
    }

    result =
      CalendarCircuitBreaker.call(:outlook, fn ->
        CalendarAPI.make_request_with_body(:post, "/subscriptions", token, body)
      end)

    case unwrap_breaker_result(result) do
      {:ok, response} when is_map(response) ->
        {:ok,
         %{
           graph_subscription_id: response["id"],
           graph_subscription_expires_at: expires_at(response)
         }}

      error ->
        error
    end
  end

  # Another calendar's failure is logged once, by `Outlook.SyncCycle`.
  defp fetch_initial_delta(token, feed) do
    result =
      CalendarCircuitBreaker.with_breaker(:outlook, [quiet: feed != :default], fn ->
        Paging.delta_all(token, {:start, CalendarFeed.delta_path(feed), initial_delta_params()})
      end)

    case unwrap_breaker_result(result) do
      {:ok, {:ok, events, delta_link}} ->
        {:ok, {events, delta_link}}

      error ->
        error
    end
  end

  # `calendarView/delta` requires `startDateTime` + `endDateTime` on the very
  # first request; the returned `$deltatoken` thereafter encodes that window,
  # fixed at these dates, so subsequent calls (using the stored deltaLink
  # as-is) do not repeat them. The window does not move with time: a link is
  # replaced by a fresh bootstrap once it is old (`DeltaSync.rebootstrap_due?/2`).
  defp initial_delta_params do
    {start_time, end_time} = Sync.window()

    %{
      "startDateTime" => DateTime.to_iso8601(start_time),
      "endDateTime" => DateTime.to_iso8601(end_time)
    }
  end

  defp parse_iso8601_datetime(nil), do: nil

  defp parse_iso8601_datetime(dt_string) do
    case DateTime.from_iso8601(dt_string) do
      {:ok, dt, _offset} -> DateTime.truncate(dt, :second)
      _error -> nil
    end
  end

  defp persist_subscription(integration, attrs) do
    case CalendarIntegrationWebhookQueries.update_graph_subscription(integration, attrs) do
      {:ok, updated} -> {:ok, updated}
      {:error, changeset} -> {:error, {:db_error, changeset}}
    end
  end
end
