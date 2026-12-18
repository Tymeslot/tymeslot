defmodule Tymeslot.Workers.ReregisterOutlookSubscriptionWorker do
  @moduledoc """
  Oban worker that re-registers a Microsoft Graph subscription for an
  Outlook Calendar integration.

  Enqueued by the lifecycle controller when Graph sends a
  `reauthorizationRequired` or `subscriptionRemoved` event. Using an Oban
  job instead of a raw Task.Supervisor spawn gives us:

  - **Deduplication**: `unique` prevents multiple concurrent re-registrations
    for the same integration (e.g., when Graph sends a batch of lifecycle
    events for the same subscription).
  - **Retries**: Oban retries on transient failures with backoff.
  - **Observability**: Jobs are visible in the Oban dashboard.

  Refused credentials flag the integration for reconnection instead of
  retrying. Graph keeps sending lifecycle events for a subscription that
  outlives the owner's grant, so an integration already awaiting reconnection
  can reach this worker.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 3,
    unique: [period: 120, keys: [:calendar_integration_id]]

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Workers.ReauthOutcome

  @behaviour ExpectedJobOutcome

  # The integration is gone, or only its owner can fix it by reconnecting.
  @integration_gone "Integration not found"
  @credentials_rejected "Microsoft Graph rejected credentials — reauthentication required"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason in [@integration_gone, @credentials_rejected] or
        reason == ReauthHandling.discard_reason()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"calendar_integration_id" => integration_id}}) do
    case CalendarIntegrationQueries.get(integration_id) do
      {:ok, integration} ->
        case OutlookCalendarAPI.register_graph_subscription(integration) do
          {:ok, _updated} ->
            Logger.info("Outlook Graph subscription re-registered",
              integration_id: integration.id
            )

            :ok

          {:error, :unauthorized, _message} ->
            Logger.warning(
              "Outlook Graph subscription re-registration unauthorised; flagging for reauth",
              integration_id: integration.id
            )

            handle_credentials_rejected(integration)

          # Any other Graph error status arrives as `{:error, type, message}`,
          # every other failure as `{:error, reason}`; both are worth a retry.
          {:error, type, message} ->
            log_failure(integration, {type, message})
            {:error, type}

          {:error, reason} ->
            log_failure(integration, reason)
            {:error, reason}
        end

      {:error, :not_found} ->
        Logger.warning("Integration not found for Graph subscription re-registration",
          calendar_integration_id: integration_id
        )

        {:discard, @integration_gone}

      {:error, :requires_reencryption, integration} ->
        ReauthOutcome.handle_reauth_required(integration)
    end
  end

  # Retrying a refused credential cannot help; only the owner reconnecting can.
  defp handle_credentials_rejected(integration) do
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

  defp log_failure(integration, reason) do
    Logger.error("Outlook Graph subscription re-registration failed",
      integration_id: integration.id,
      reason: LogFormat.reason(reason)
    )
  end
end
