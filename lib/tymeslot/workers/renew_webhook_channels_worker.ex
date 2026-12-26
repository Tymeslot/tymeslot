defmodule Tymeslot.Workers.RenewWebhookChannelsWorker do
  @moduledoc """
  Oban worker that proactively renews expiring Google Calendar push channels
  and Microsoft Graph subscriptions.

  Runs daily at 02:00 UTC. Fetches all integrations whose webhook channel or
  Graph subscription expires within the next 48 hours, then re-registers each
  one. A random stagger of 0–30 seconds between renewals avoids burst traffic
  to provider APIs.

  When `WEBHOOK_BASE_URL` is configured, the same run also backfills
  integrations that have no channel/subscription yet — those connected before
  push was enabled. The daily cadence doubles as retry throttling: a
  registration that keeps failing is retried at most once per day rather than
  on every fallback-sync tick.

  Between runs, `enqueue_google_renewal/1` asks for one integration's renewal:
  a Google channel watches the calendar bookings go to, so it has to be
  replaced when the owner chooses another.

  ## Repeated runs

  A per-integration job may run twice for one renewal: the Oban lifeline
  re-runs a job whose node stopped before Oban recorded its outcome. Each run
  therefore first re-reads the stored channel or subscription and does nothing
  if it no longer expires inside the renewal window, which is what a first
  run that finished its renewal leaves behind.

  Outlook renewals extend the stored Graph subscription in place (see
  `Tymeslot.Integrations.Calendar.Outlook.GraphSubscription.register/1`), so
  even a repeat that gets past that check creates nothing new. Google offers
  no way to extend a push channel, so a renewal always opens a new one and,
  once it is stored, stops the one it replaces (see
  `Tymeslot.Integrations.Calendar.Google.PushChannel`). If the node stops
  after Google accepted the new channel and before it was stored, the next run
  opens another. The unrecorded channel expires on its own, and its
  notifications are rejected because they match no stored channel id.
  """

  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 3,
    # Just under the daily crontab interval: uniqueness counts from the
    # previous job's insertion, so a full day would swallow the next day's
    # job whenever the cron plugin inserts it a moment early.
    unique: [period: 85_800]

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Workers.ReauthOutcome

  # How far ahead an expiring channel or subscription is renewed.
  @renewal_window_hours 48

  # The two providers differ only in which API call registers the subscription
  # and what it is called in the logs. The outcome is decided once for both in
  # `handle_renewal/3`, apart from what an `:unauthorized` means.
  @renewal_labels %{
    "google" => "Google Calendar push channel",
    "outlook" => "Outlook Graph subscription"
  }

  @behaviour ExpectedJobOutcome

  # The integration is gone, or only its owner can fix it by reconnecting.
  @integration_gone "Integration not found"
  @calendar_gone "Booking calendar not found — user action required"
  @credentials_rejected "Microsoft Graph rejected credentials — reauthentication required"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason in [@integration_gone, @calendar_gone, @credentials_rejected] or
        reason == ReauthHandling.discard_reason()

  @doc """
  Enqueues the renewal of one Google integration's push channel, as the daily
  run would, for a channel that has stopped watching the booking calendar.

  A renewal already waiting stands for this one. One that is running does not:
  it may have read the integration before the change.
  """
  @spec enqueue_google_renewal(pos_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_google_renewal(integration_id) do
    integration_id
    |> renewal_args("google")
    |> new(unique: [period: :infinity, states: [:available, :scheduled, :retryable, :suspended]])
    |> Oban.insert()
  end

  # Batch entry point: enumerate expiring integrations and schedule one
  # per-integration renewal job with a staggered `schedule_in` delay.
  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) when not is_map_key(args, "calendar_integration_id") do
    google_ids = schedule_google_renewals()
    outlook_ids = schedule_outlook_renewals()

    Logger.info("Webhook channel renewal jobs scheduled",
      google_channels_scheduled: length(google_ids),
      outlook_subscriptions_scheduled: length(outlook_ids)
    )

    :ok
  end

  # Per-integration renewal: renew a single integration's webhook channel.
  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"calendar_integration_id" => integration_id, "provider" => provider}
      }) do
    case CalendarIntegrationQueries.get(integration_id) do
      {:ok, integration} ->
        integration = CalendarIntegrationSchema.decrypt_oauth_tokens(integration)
        renew_if_due(integration, provider)

      {:error, :not_found} ->
        Logger.warning("Integration not found for webhook renewal; discarding",
          calendar_integration_id: integration_id
        )

        {:discard, @integration_gone}

      {:error, :requires_reencryption, integration} ->
        ReauthOutcome.handle_reauth_required(integration)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp schedule_google_renewals do
    expiring =
      CalendarIntegrationWebhookQueries.list_expiring_google_channels(@renewal_window_hours)

    unregistered =
      backfill(&CalendarIntegrationWebhookQueries.list_unregistered_google_channels/0)

    schedule_renewal_jobs(expiring ++ unregistered, "google")
  end

  defp schedule_outlook_renewals do
    expiring =
      CalendarIntegrationWebhookQueries.list_expiring_outlook_subscriptions(@renewal_window_hours)

    unregistered =
      backfill(&CalendarIntegrationWebhookQueries.list_unregistered_outlook_subscriptions/0)

    schedule_renewal_jobs(expiring ++ unregistered, "outlook")
  end

  # Push registration backfill: integrations connected before WEBHOOK_BASE_URL
  # was configured have no channel/subscription. When push is enabled, fold them
  # into the daily run so they adopt push automatically. Expiring and unregistered
  # lists are disjoint (expiring requires a non-nil id, unregistered requires nil),
  # so no deduplication is needed. When push is disabled the backfill is skipped
  # entirely, leaving polling-only deployments untouched.
  defp backfill(list_fun) do
    if push_enabled?(), do: list_fun.(), else: []
  end

  defp push_enabled? do
    case AppEnv.get_env(:tymeslot, :webhook_base_url) do
      url when is_binary(url) -> String.trim(url) != ""
      _other -> false
    end
  end

  defp schedule_renewal_jobs(integrations, provider) do
    integrations
    |> Enum.with_index()
    |> Enum.flat_map(fn {integration, index} ->
      stagger = index * Enum.random(5..30)

      case integration.id
           |> renewal_args(provider)
           |> new(schedule_in: stagger)
           |> Oban.insert() do
        {:ok, _job} ->
          [integration.id]

        {:error, reason} ->
          Logger.warning("Failed to enqueue webhook renewal job",
            calendar_integration_id: integration.id,
            provider: provider,
            error: LogFormat.reason(reason)
          )

          []
      end
    end)
  end

  defp renewal_args(integration_id, provider),
    do: %{"calendar_integration_id" => integration_id, "provider" => provider}

  defp renew_if_due(integration, provider) do
    if renewal_due?(integration, provider) do
      renew_single(integration, provider)
    else
      Logger.info("Webhook channel already renewed; nothing to do",
        calendar_integration_id: integration.id,
        channel_kind: @renewal_labels[provider]
      )

      :ok
    end
  end

  defp renewal_due?(integration, "google"),
    do: due?(integration.google_channel_id, integration.google_channel_expires_at)

  defp renewal_due?(integration, "outlook"),
    do: due?(integration.graph_subscription_id, integration.graph_subscription_expires_at)

  defp due?(nil, _expires_at), do: true
  defp due?(_id, nil), do: true

  defp due?(_id, %DateTime{} = expires_at) do
    horizon = DateTime.add(DateTime.utc_now(), @renewal_window_hours, :hour)
    DateTime.compare(expires_at, horizon) != :gt
  end

  defp renew_single(integration, "google" = provider) do
    api = Config.google_calendar_api_module()

    integration
    |> api.register_push_channel()
    |> handle_renewal(integration, provider)
  end

  defp renew_single(integration, "outlook" = provider) do
    api = Config.outlook_calendar_api_module()

    integration
    |> api.register_graph_subscription()
    |> handle_renewal(integration, provider)
  end

  defp handle_renewal({:ok, _updated}, _integration, _provider), do: :ok

  defp handle_renewal({:error, :webhook_base_url_not_configured}, integration, provider) do
    Logger.warning("Webhook base URL not configured; skipping renewal",
      calendar_integration_id: integration.id,
      channel_kind: @renewal_labels[provider]
    )

    :ok
  end

  # The channel endpoint is calendar-scoped, so a 404 means the calendar this
  # integration books into is gone at the provider (see
  # `Integrations.Calendar.HTTP.not_found_message/1`). Retrying re-asks a
  # settled question, and the third attempt raises a permanent-failure admin
  # alert every single day about a condition only the owner can resolve. Flag
  # for reconnection and discard, matching what the sync workers already do
  # with the same 404.
  defp handle_renewal({:error, :not_found, _reason}, integration, provider) do
    Logger.warning(
      "Booking calendar no longer exists; flagging integration for reconnection",
      calendar_integration_id: integration.id,
      provider: provider
    )

    ReauthOutcome.flag_for_reconnection(
      integration,
      booking_calendar_missing_message(provider),
      @calendar_gone,
      :calendar_gone
    )
  end

  # Retrying a refused credential cannot help; only the owner reconnecting can.
  # Outlook only: Google also answers 401 when the webhook domain is not
  # verified, which is the operator's to fix and has to keep alerting.
  defp handle_renewal({:error, :unauthorized, _reason}, integration, "outlook" = provider) do
    Logger.warning("Webhook renewal unauthorised; flagging integration for reconnection",
      calendar_integration_id: integration.id,
      provider: provider
    )

    ReauthOutcome.flag_for_reconnection(
      integration,
      dgettext_noop(
        "integrations_calendar",
        "Microsoft rejected the stored credentials. Please reconnect the integration."
      ),
      @credentials_rejected,
      :rejected_credentials
    )
  end

  # Reported to the operator already; the message would hide that.
  defp handle_renewal({:error, :oauth_client_rejected, _message}, integration, provider),
    do: log_renewal_failure(integration, provider, :oauth_client_rejected)

  defp handle_renewal({:error, _type, reason}, integration, provider),
    do: log_renewal_failure(integration, provider, reason)

  defp handle_renewal({:error, reason}, integration, provider),
    do: log_renewal_failure(integration, provider, reason)

  defp log_renewal_failure(integration, provider, reason) do
    Logger.error("Failed to renew webhook channel",
      calendar_integration_id: integration.id,
      channel_kind: @renewal_labels[provider],
      error: LogFormat.reason(reason)
    )

    {:error, reason}
  end

  # Separate clauses rather than an interpolated provider name: gettext
  # extracts literals, so an interpolated msgid could never be translated.
  defp booking_calendar_missing_message("google") do
    dgettext_noop(
      "integrations_calendar",
      "The booking calendar no longer exists on Google. Please reconnect the integration and choose a different calendar."
    )
  end

  defp booking_calendar_missing_message("outlook") do
    dgettext_noop(
      "integrations_calendar",
      "The booking calendar no longer exists on Outlook. Please reconnect the integration and choose a different calendar."
    )
  end
end
