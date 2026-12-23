defmodule Tymeslot.Workers.DeadChannelAlertWorker do
  @moduledoc """
  Oban worker that tells the operator about push channels that have died: a
  live Google channel or Microsoft Graph subscription that left a change
  unannounced (`Tymeslot.Integrations.Calendar.PushSilence`) and has sent no
  notification in the hour since. A quiet calendar has no change to announce
  and is never among them.

  Runs every 6 hours. Each run that finds any raises one
  `:calendar_channels_silent` admin alert naming them all, which is
  deduplicated on the set of integrations, and logs a warning for each that
  the previous run did not report.

  Nothing is re-registered: the calendars are still synced every 15 minutes
  by `FallbackSyncSweepWorker`, only later than a notification would have
  them, and a channel is replaced when it expires.
  """

  use Oban.Worker,
    queue: :calendar_integrations,
    max_attempts: 1,
    unique: [period: 21_600, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  require Logger

  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries

  # How long a notification may be late. The sweep can see a change moments
  # before its notification arrives.
  @grace_hours 1

  # The cron interval (`config/config.exs`): what became due within it was not
  # reported by the previous run.
  @run_interval_hours 6

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    due_before = DateTime.add(DateTime.utc_now(), -@grace_hours, :hour)
    previously_due_before = DateTime.add(due_before, -@run_interval_hours, :hour)
    silent = CalendarIntegrationWebhookQueries.list_silent_channels(due_before)

    silent
    |> Enum.reject(&DateTime.before?(&1.unannounced_change_seen_at, previously_due_before))
    |> Enum.each(&warn/1)

    if silent != [], do: alert(silent)

    Logger.info("DeadChannelAlertWorker complete", total_flagged: length(silent))
    :ok
  end

  defp warn(integration) do
    Logger.warning("Calendar push channel silent: a change arrived without a notification",
      calendar_integration_id: integration.id,
      provider: integration.provider,
      user_id: integration.user_id,
      unannounced_change_seen_at: DateTime.to_iso8601(integration.unannounced_change_seen_at),
      last_notification_at: format_timestamp(last_notification_at(integration))
    )
  end

  defp alert(silent) do
    AdminAlerts.report(:calendar_channels_silent,
      summary: "Calendar push channels have stopped announcing changes",
      context: %{
        calendar_integration_ids: silent |> Enum.map(& &1.id) |> Enum.sort(),
        providers: Enum.frequencies_by(silent, & &1.provider)
      }
    )
  end

  defp last_notification_at(%{provider: "google"} = integration),
    do: integration.last_google_notification_at

  defp last_notification_at(%{provider: "outlook"} = integration),
    do: integration.last_outlook_notification_at

  defp format_timestamp(nil), do: "never"
  defp format_timestamp(%DateTime{} = timestamp), do: DateTime.to_iso8601(timestamp)
end
