defmodule Tymeslot.Integrations.Calendar.Webhooks do
  @moduledoc """
  Handles calendar provider push notifications once the web layer has parsed
  them out of the request.

  Each handler finds the integration a notification belongs to, checks the
  secret the provider echoes back against the one stored at registration,
  applies the per-integration rate limit, and enqueues the background work the
  notification calls for:

    * a Google push notification enqueues an incremental calendar sync;
    * a Microsoft Graph change notification enqueues a sync of the one event
      it names;
    * a Microsoft Graph lifecycle notification enqueues a token refresh and a
      subscription re-registration (`reauthorizationRequired`), only the
      re-registration (`subscriptionRemoved`), or a refresh of the whole
      calendar (`missed`: Graph could not deliver some change notifications
      and does not say which).

  Each notification handled is counted as received
  (`Telemetry.push_received/3`), `:accepted` when it led to work and
  `:rejected` when it was dropped or its work could not be queued. The entries
  of a Graph batch that are never looked at are not: those past the batch
  limit, and a lifecycle batch's repeats of one subscription.

  Unknown, unverifiable and rate-limited notifications are dropped without
  side effects. The callers acknowledge every notification regardless of the
  outcome, so providers do not retry, and none of these functions raise on a
  failed enqueue: the failure is logged instead.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.TokenRefreshJob
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SharedSecret
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker
  alias Tymeslot.Workers.ReregisterOutlookSubscriptionWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  @type integration :: CalendarIntegrationSchema.t()

  # Bounds the lookups and job inserts one Graph request can cause.
  @max_notifications_per_batch 50

  # Gives the token refresh a head start before the subscription it
  # re-registers needs the refreshed token.
  @reregistration_delay_after_refresh_seconds 30

  @doc """
  Handles a Google Calendar push notification identified by the
  `X-Goog-Channel-ID` and `X-Goog-Channel-Token` header values.

  Enqueues a `SyncGoogleCalendarWorker` job for the integration owning the
  channel and records the notification time. A missing header is passed as an
  empty string and fails verification.
  """
  @spec handle_google_notification(String.t(), String.t()) ::
          :ok | {:error, :not_found | :invalid_token | :rate_limited | :enqueue_failed}
  def handle_google_notification(channel_id, channel_token)
      when is_binary(channel_id) and is_binary(channel_token) do
    result =
      with {:ok, integration} <-
             CalendarIntegrationWebhookQueries.get_by_google_channel_id(channel_id),
           :ok <- verify_google_token(integration, channel_id, channel_token),
           :ok <- check_rate_limit(integration, "Google Calendar webhook rate limited"),
           :ok <- enqueue_google_sync(integration) do
        touch_notification_at(integration, :last_google_notification_at)
      end

    record_push(result, :google, :notification)
    result
  end

  @doc """
  Handles the `value` list of a Microsoft Graph change notification payload.

  Each notification whose subscription and `clientState` match an integration
  enqueues a `SyncOutlookCalendarWorker` job for the event in its
  `resourceData` and records the notification time. Only the first
  #{@max_notifications_per_batch} notifications are considered, and a payload
  that is not a list of objects carrying a string `subscriptionId` is dropped
  rather than raised on.
  """
  @spec handle_outlook_notifications(term()) :: :ok
  def handle_outlook_notifications(notifications) do
    notifications = accepted_notifications(notifications, :outlook_notifications)

    integrations_by_subscription_id =
      notifications
      |> Enum.map(& &1["subscriptionId"])
      |> Enum.uniq()
      |> load_integrations_by_subscription_id()

    Enum.each(notifications, fn notification ->
      notification
      |> handle_outlook_notification(integrations_by_subscription_id)
      |> record_push(:outlook, :notification)
    end)
  end

  @doc """
  Handles the `value` list of a Microsoft Graph lifecycle notification payload.

  Only the first event per subscription is acted on, and only the first
  #{@max_notifications_per_batch} events are considered. A payload that is not
  a list of objects carrying a string `subscriptionId` is dropped rather than
  raised on. See the module
  documentation for what each lifecycle event enqueues.
  """
  @spec handle_outlook_lifecycle_notifications(term()) :: :ok
  def handle_outlook_lifecycle_notifications(notifications) do
    notifications
    |> accepted_notifications(:outlook_lifecycle)
    |> Enum.uniq_by(& &1["subscriptionId"])
    |> Enum.each(fn notification ->
      notification |> handle_lifecycle_notification() |> record_push(:outlook, :lifecycle)
    end)
  end

  # Google

  defp verify_google_token(integration, channel_id, channel_token) do
    if SharedSecret.matches?(channel_token, integration.google_channel_secret) do
      :ok
    else
      Logger.warning("Google Calendar webhook: token verification failed",
        channel_id: channel_id,
        integration_id: integration.id
      )

      {:error, :invalid_token}
    end
  end

  defp enqueue_google_sync(integration) do
    %{"calendar_integration_id" => integration.id}
    |> SyncGoogleCalendarWorker.new()
    |> insert_job(integration, "Failed to enqueue SyncGoogleCalendarWorker")
  end

  # Outlook change notifications

  defp load_integrations_by_subscription_id([]), do: %{}

  defp load_integrations_by_subscription_id(subscription_ids) do
    subscription_ids
    |> CalendarIntegrationWebhookQueries.get_by_graph_subscription_ids()
    |> Map.new(&{&1.graph_subscription_id, &1})
  end

  defp handle_outlook_notification(
         %{"subscriptionId" => subscription_id} = notification,
         integrations
       ) do
    with {:ok, integration} <- Map.fetch(integrations, subscription_id),
         :ok <-
           verify_client_state(
             integration,
             notification,
             "Outlook Calendar webhook: clientState verification failed"
           ),
         :ok <- check_rate_limit(integration, "Outlook Calendar webhook rate limited") do
      sync_outlook_resource(integration, notification)
    end
  end

  defp handle_outlook_notification(_notification, _integrations), do: {:error, :malformed}

  defp sync_outlook_resource(integration, notification) do
    case get_in(notification, ["resourceData", "id"]) do
      nil ->
        Logger.warning("Outlook webhook notification missing resourceData",
          subscription_id: notification["subscriptionId"]
        )

        {:error, :missing_resource}

      graph_resource_id ->
        # Only a queued sync counts as a notification received: the timestamp
        # is what `PushSilence` tells a silent channel from a working one by,
        # so a run of failed inserts must not look healthy.
        with :ok <- enqueue_outlook_sync(integration, graph_resource_id) do
          touch_notification_at(integration, :last_outlook_notification_at)
        end
    end
  end

  defp enqueue_outlook_sync(integration, graph_resource_id) do
    %{
      "calendar_integration_id" => integration.id,
      "graph_resource_id" => graph_resource_id,
      "account_id" => integration.provider_account_id
    }
    |> SyncOutlookCalendarWorker.new()
    |> insert_job(integration, "Failed to enqueue SyncOutlookCalendarWorker")
  end

  # Outlook lifecycle notifications

  defp handle_lifecycle_notification(
         %{"subscriptionId" => subscription_id, "lifecycleEvent" => event_type} = notification
       ) do
    with {:ok, integration} <-
           CalendarIntegrationWebhookQueries.get_by_graph_subscription_id(subscription_id),
         :ok <-
           verify_client_state(
             integration,
             notification,
             "Outlook lifecycle: clientState verification failed"
           ),
         :ok <- check_rate_limit(integration, "Outlook lifecycle webhook rate limited") do
      handle_lifecycle_event(integration, event_type)
    end
  end

  defp handle_lifecycle_notification(_notification), do: {:error, :malformed}

  defp handle_lifecycle_event(integration, "reauthorizationRequired") do
    Logger.info("Outlook Graph subscription requires reauthorization",
      integration_id: integration.id,
      graph_subscription_id: integration.graph_subscription_id
    )

    %{"integration_id" => integration.id}
    |> TokenRefreshJob.new()
    |> insert_job(integration, "Failed to enqueue TokenRefreshJob")

    enqueue_reregistration(integration,
      schedule_in: @reregistration_delay_after_refresh_seconds
    )
  end

  defp handle_lifecycle_event(integration, "subscriptionRemoved") do
    Logger.info("Outlook Graph subscription removed; re-registering",
      integration_id: integration.id,
      graph_subscription_id: integration.graph_subscription_id
    )

    enqueue_reregistration(integration, [])
  end

  # The event names no resource, so only a refresh of the calendar finds what
  # was missed. It is not a change notification, so
  # `last_outlook_notification_at`, which `PushSilence` reads as one, stays
  # as it is.
  defp handle_lifecycle_event(integration, "missed") do
    Logger.info("Outlook Graph missed change notifications; refreshing the calendar",
      integration_id: integration.id,
      graph_subscription_id: integration.graph_subscription_id
    )

    integration.id
    |> RefreshOutlookCalendarWorker.enqueue()
    |> enqueue_result(integration, "Failed to enqueue RefreshOutlookCalendarWorker")
  end

  defp handle_lifecycle_event(integration, event_type) do
    Logger.warning("Outlook lifecycle: unrecognised event type",
      integration_id: integration.id,
      lifecycle_event: event_type
    )

    {:error, :unrecognised_event}
  end

  defp enqueue_reregistration(integration, opts) do
    %{"calendar_integration_id" => integration.id}
    |> ReregisterOutlookSubscriptionWorker.new(opts)
    |> insert_job(integration, "Failed to enqueue ReregisterOutlookSubscriptionWorker")
  end

  # Shared

  # One count per notification handled, whichever way that ended.
  defp record_push(result, provider, type),
    do: Telemetry.push_received(provider, type, if(result == :ok, do: :accepted, else: :rejected))

  # Graph sends a list of notification objects, each naming its subscription.
  # The endpoints are public, so anything else can arrive too, and every
  # payload is acknowledged either way: drop what does not fit that shape
  # rather than raise past the `Access` reads the handlers make on each entry,
  # or past the subscription-id lookup, which cannot cast a number or a map.
  defp accepted_notifications(notifications, endpoint) when is_list(notifications) do
    case notifications
         |> Enum.take(@max_notifications_per_batch)
         |> Enum.split_with(&names_subscription?/1) do
      {accepted, []} ->
        accepted

      {accepted, rejected} ->
        Logger.debug("Calendar webhook: dropped notification entries without a subscription id",
          endpoint: endpoint,
          dropped_count: length(rejected)
        )

        Enum.each(rejected, fn _entry -> record_dropped(endpoint) end)
        accepted
    end
  end

  defp accepted_notifications(_value, endpoint) do
    Logger.debug("Calendar webhook: dropped a notification value that is not a list",
      endpoint: endpoint
    )

    record_dropped(endpoint)
    []
  end

  defp record_dropped(:outlook_notifications),
    do: Telemetry.push_received(:outlook, :notification, :rejected)

  defp record_dropped(:outlook_lifecycle),
    do: Telemetry.push_received(:outlook, :lifecycle, :rejected)

  defp names_subscription?(%{"subscriptionId" => id}) when is_binary(id), do: true
  defp names_subscription?(_entry), do: false

  defp verify_client_state(integration, notification, failure_message) do
    if SharedSecret.matches?(notification["clientState"], integration.graph_client_state) do
      :ok
    else
      Logger.warning(failure_message,
        subscription_id: notification["subscriptionId"],
        integration_id: integration.id
      )

      {:error, :invalid_client_state}
    end
  end

  defp check_rate_limit(integration, message) do
    case RateLimiter.check(:calendar_webhook, integration.id) do
      :ok ->
        :ok

      {:error, :rate_limited, _message} ->
        Logger.warning(message, integration_id: integration.id)
        {:error, :rate_limited}

      # An integration without a stored id cannot be counted, so it is
      # refused as an exhausted one would be.
      {:error, :invalid_id} ->
        {:error, :rate_limited}
    end
  end

  defp insert_job(job, integration, failure_message),
    do: job |> Oban.insert() |> enqueue_result(integration, failure_message)

  defp enqueue_result({:ok, _job}, _integration, _failure_message), do: :ok

  defp enqueue_result({:error, reason}, integration, failure_message) do
    Logger.error(failure_message,
      integration_id: integration.id,
      reason: LogFormat.reason(reason)
    )

    {:error, :enqueue_failed}
  end

  defp touch_notification_at(integration, field) do
    case CalendarIntegrationWebhookQueries.touch_notification_at(integration, field) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.error("Failed to update the webhook notification timestamp",
          integration_id: integration.id,
          field: field,
          reason: LogFormat.reason(changeset)
        )

        :ok
    end
  end
end
