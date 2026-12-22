defmodule Tymeslot.Integrations.HealthCheck.AutoPause do
  @moduledoc """
  Pauses integrations whose health state has been unhealthy long enough
  that continuing to probe them is wasted work. Run once a day by
  `Tymeslot.Workers.IntegrationAutoPauseWorker`.
  Pausing sets `is_active: false` on the integration so the scheduled probe
  loop stops enqueueing work for it, and sends a one-off "paused"
  notification email. Each run raises at most one aggregate admin alert
  through `Tymeslot.Integrations.HealthCheck.Alerting.report_auto_pauses/2`.

  ## Triggers (dual threshold)

  Either of the following marks an integration as pausable:

    * **Sustained hard failures** — `consecutive_hard_failures >=
      :auto_pause_hard_failure_count` (default 168 ≈ ~7 days at the 1-hour
      unhealthy probe cadence). Catches the "token revoked, server gone"
      case quickly. The counter only ticks on hard failures and is reset by
      *any* success, so this cleanly excludes flappy integrations.

    * **Prolonged unhealthy streak** — `became_unhealthy_at <
      now - :auto_pause_cutoff_days` (default 14 days). Catches the
      ambiguous slow-decay case where probes occasionally succeed but the
      integration never reaches the 2-success healthy threshold. The
      `became_unhealthy_at` timestamp is reset by full recovery through the
      probe and by user actions (`HealthCheck.mark_user_recovered/2`), so a
      real recovery anywhere inside the 14 days clears the timer. A single
      successful sync deliberately does not: it clears only the failed-sync
      streak (`HealthCheck.mark_synced_successfully/2`), because otherwise a
      server answering one sync a day would reset this timer daily and never
      be paused.

  Both triggers also require the *current* status to be `:unhealthy`, so an
  integration that's working today but was broken in the past is never
  paused.

  ## Why pause and not delete

  We never delete an integration on the user's behalf. Pausing preserves the
  user's settings, calendar selections, and history; reactivating restores
  the integration and resets the health monitor.

  ## Idempotency

  The pause query filters by `s.status == :unhealthy`, so an already-paused
  integration won't be picked up again on the next run (its row is unchanged
  because the probe loop skips inactive integrations and never updates the
  status). The "paused" email scheduler also has a 90-day uniqueness window
  as a belt-and-suspenders defence against duplicates.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.HealthCheck.Alerting
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Integrations.Shared.IntegrationTypes
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Integrations.Video

  @default_cutoff_days 14
  @default_hard_failure_count 168

  @doc """
  Pauses every integration past either trigger, emails each owner and
  raises one admin alert for the run.
  """
  @spec run() :: :ok
  def run do
    cutoff_days = cutoff_days()
    hard_failure_threshold = hard_failure_threshold()
    calendar_cutoff = DateTime.add(Clock.utc_now(), -cutoff_days * 24 * 3600, :second)

    paused_calendar = pause_type(:calendar, calendar_cutoff, hard_failure_threshold)
    paused_video = pause_type(:video, calendar_cutoff, hard_failure_threshold)

    Logger.info("Integration auto-pause pass complete",
      cutoff_days: cutoff_days,
      hard_failure_threshold: hard_failure_threshold,
      paused_calendar: length(paused_calendar),
      paused_video: length(paused_video)
    )

    # One alert for the whole run, however many were paused: each owner is
    # already emailed, and the operator needs the count, not a message each.
    Alerting.report_auto_pauses(%{calendar: paused_calendar, video: paused_video})

    :ok
  end

  # The ids of the integrations this run actually paused.
  defp pause_type(type, calendar_cutoff, hard_failure_threshold) do
    type
    |> IntegrationHealthStateQueries.list_pausable(calendar_cutoff, hard_failure_threshold)
    |> Enum.filter(&(pause_one(type, &1, calendar_cutoff, hard_failure_threshold) == :ok))
    |> Enum.map(& &1.integration_id)
  end

  defp pause_one(type, row, calendar_cutoff, hard_failure_threshold) do
    case fetch_active_integration(type, row.integration_id) do
      {:ok, integration} ->
        # Re-read the health state immediately before deactivating to guard
        # against the race where a concurrent sync worker reset the row to
        # "healthy" after list_pausable returned the stale unhealthy snapshot.
        case IntegrationHealthStateQueries.get(type, row.integration_id) do
          {:ok, %{status: :unhealthy} = fresh_row} ->
            case deactivate(type, integration) do
              {:ok, paused} ->
                trigger = pause_trigger(fresh_row, calendar_cutoff, hard_failure_threshold)

                Logger.info("Auto-pausing integration",
                  type: type,
                  integration_id: row.integration_id,
                  trigger: trigger,
                  consecutive_hard_failures: fresh_row.consecutive_hard_failures,
                  became_unhealthy_at: fresh_row.became_unhealthy_at
                )

                Telemetry.auto_paused(type, paused.provider, trigger)
                schedule_email(type, paused, row.user_id, days_unhealthy(fresh_row))
                :ok

              {:error, changeset} ->
                Logger.error("Failed to auto-pause integration",
                  type: type,
                  integration_id: row.integration_id,
                  error: LogFormat.reason(changeset)
                )

                :error
            end

          {:ok, _recovered} ->
            Logger.info("Skipping auto-pause — integration recovered since list_pausable ran",
              type: type,
              integration_id: row.integration_id
            )

            :skip

          {:error, :not_found} ->
            :skip
        end

      :skip ->
        :skip
    end
  end

  @spec pause_trigger(IntegrationHealthStateSchema.t(), DateTime.t(), non_neg_integer()) ::
          :sustained_hard_failures | :prolonged_unhealthy | :both
  defp pause_trigger(row, calendar_cutoff, hard_failure_threshold) do
    hard? = row.consecutive_hard_failures >= hard_failure_threshold

    prolonged? =
      not is_nil(row.became_unhealthy_at) and
        DateTime.compare(row.became_unhealthy_at, calendar_cutoff) == :lt

    case {hard?, prolonged?} do
      {true, true} -> :both
      {true, false} -> :sustained_hard_failures
      {false, true} -> :prolonged_unhealthy
      # Should never reach here — the query guarantees at least one is true.
      {false, false} -> :prolonged_unhealthy
    end
  end

  # The whole days the owner's email says the integration has been failing:
  # the hard-failure trigger pauses well before the cutoff, so the cutoff
  # would overstate it. That trigger does not need `became_unhealthy_at`
  # either, and a streak that long has lasted at least a day.
  defp days_unhealthy(%{became_unhealthy_at: nil}), do: 1

  defp days_unhealthy(%{became_unhealthy_at: since}),
    do: max(DateTime.diff(Clock.utc_now(), since, :day), 1)

  defp fetch_active_integration(type, integration_id) do
    case IntegrationTypes.queries(type).get(integration_id) do
      {:ok, %{is_active: true} = integration} ->
        {:ok, integration}

      {:ok, _inactive} ->
        :skip

      {:error, :not_found} ->
        :skip

      {:error, :requires_reencryption, _stale} ->
        # The decryption-failure path already flags reauth; we don't need to
        # also deactivate. Skip so a later sweep can pick it up if it stays
        # unhealthy.
        :skip
    end
  end

  # Through the domain rather than the row: pausing the user's primary
  # calendar must hand that role to another calendar, under the same lock as
  # the user's own toggle.
  defp deactivate(:calendar, integration), do: Management.pause_integration(integration)
  defp deactivate(:video, integration), do: Video.pause_integration(integration)

  defp schedule_email(type, integration, user_id, days_unhealthy) do
    case UserQueries.get_user(user_id) do
      {:ok, user} ->
        EmailScheduler.schedule_integration_paused_notification(
          user,
          integration,
          type,
          days_unhealthy
        )

      {:error, _reason} ->
        Logger.warning("User not found for paused notification",
          integration_id: integration.id,
          user_id: user_id
        )

        :ok
    end
  end

  defp cutoff_days do
    AppEnv.get_env(:tymeslot, :auto_pause_cutoff_days, @default_cutoff_days)
  end

  defp hard_failure_threshold do
    AppEnv.get_env(
      :tymeslot,
      :auto_pause_hard_failure_count,
      @default_hard_failure_count
    )
  end
end
