defmodule Tymeslot.Integrations.HealthCheck.AutoPause do
  @moduledoc """
  Pauses integrations whose health state has been unhealthy long enough
  that continuing to probe them is wasted work. Run once a day by
  `Tymeslot.Workers.IntegrationAutoPauseWorker`.
  Pausing takes the integration out of the scheduled probe loop and sends a
  one-off "paused" notification email. A video integration is set
  `is_active: false`. A calendar is marked `paused_by_system_at` and stays
  active (`Tymeslot.Integrations.Calendar.SystemPause`): treating one that
  cannot be read as switched off would offer times over the owner's events.
  Each run raises at most one aggregate admin alert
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

  ## Calendars left alone

    * One awaiting reconnection (`needs_reauth`): its owner has been told to
      reconnect it (`CalendarIntegrationQueries.pausable_query/0`).

    * One read live whose probe still passes (`Monitor.probe_failing?/1`).
      Failed syncs alone make it unhealthy, but the booking page does not read
      what they sync, and may be showing correct times that a pause would
      withdraw.

  ## Why pause and not delete

  We never delete an integration on the user's behalf. Pausing preserves the
  user's settings, calendar selections, and history; reactivating restores
  the integration and resets the health monitor.

  ## Idempotency

  Each kind's `pausable_query/0` leaves out the integrations already paused,
  so none is picked up again on the next run. The "paused" email scheduler also
  has a 90-day uniqueness window as a belt-and-suspenders defence against
  duplicates.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.HealthCheck.Alerting
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Integrations.HealthCheck.Monitor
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
    # The health state is read again immediately before pausing, to guard
    # against the race where a probe or the owner reset the row after
    # list_pausable returned the stale unhealthy snapshot.
    with {:ok, integration} <- fetch_pausable_integration(type, row.integration_id),
         {:ok, fresh_row} <- IntegrationHealthStateQueries.get(type, row.integration_id),
         :ok <- still_pausable(type, integration, fresh_row) do
      trigger = pause_trigger(fresh_row, calendar_cutoff, hard_failure_threshold)
      pause_and_notify(type, integration, fresh_row, trigger)
    else
      {:skip, reason} ->
        Logger.info("Skipping auto-pause",
          type: type,
          integration_id: row.integration_id,
          reason: reason
        )

        :skip

      {:error, :not_found} ->
        :skip
    end
  end

  defp still_pausable(:calendar, %{provider: provider}, %{status: :unhealthy} = row) do
    if ProviderConfig.cached_availability?(provider) or Monitor.probe_failing?(row),
      do: :ok,
      else: {:skip, :still_readable}
  end

  defp still_pausable(:video, _integration, %{status: :unhealthy}), do: :ok
  defp still_pausable(_type, _integration, _recovered), do: {:skip, :recovered}

  defp pause_and_notify(type, integration, row, trigger) do
    case pause(type, integration) do
      {:ok, paused} ->
        Logger.info("Auto-pausing integration",
          type: type,
          integration_id: integration.id,
          trigger: trigger,
          consecutive_hard_failures: row.consecutive_hard_failures,
          became_unhealthy_at: row.became_unhealthy_at
        )

        Telemetry.auto_paused(type, paused.provider, trigger)
        schedule_email(type, paused, row.user_id, days_unhealthy(row))
        :ok

      {:error, reason} ->
        Logger.error("Failed to auto-pause integration",
          type: type,
          integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        :error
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

  defp fetch_pausable_integration(type, integration_id) do
    case IntegrationTypes.queries(type).get(integration_id) do
      {:ok, %{is_active: false}} ->
        {:skip, :inactive}

      {:ok, %{needs_reauth: true}} when type == :calendar ->
        {:skip, :needs_reauth}

      {:ok, integration} ->
        {:ok, integration}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :requires_reencryption, _stale} ->
        # The decryption-failure path already flags reauth; we don't need to
        # also pause. Skip so a later sweep can pick it up if it stays
        # unhealthy.
        {:skip, :requires_reencryption}
    end
  end

  # Through the domain rather than the row: pausing the user's primary
  # calendar must hand that role to another calendar, under the same lock as
  # the user's own toggle.
  defp pause(:calendar, integration), do: Management.pause_integration(integration)
  defp pause(:video, integration), do: Video.pause_integration(integration)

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
