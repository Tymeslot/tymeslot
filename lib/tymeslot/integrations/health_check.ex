defmodule Tymeslot.Integrations.HealthCheck do
  @moduledoc """
  Health check system for monitoring integration status and automatically
  handling failures.

  ## Architecture

  This module serves as the orchestrator for the health check system, coordinating
  between specialized domain modules:

  - `Monitor`: Tracks health state over time (persisted to DB) and detects status transitions
  - `Scheduler`: Determines when checks should run (backoff, jitter, circuit breakers)
  - `Assessor`: Executes health checks for different integration types
  - `ErrorAnalysis`: Classifies errors and determines recovery strategies
  - `ResponseHandler`: Takes action on health status changes (user notification after 48h)

  ## Orchestration Value

  This module provides:
  - Scheduling, through `Scheduler` run by `IntegrationHealthSweepWorker`
  - Public API surface for the health check system
  - Stateless orchestration functions called directly by Oban workers
  - Coordination of the check flow: Schedule → Assess → Analyze → Monitor → Respond

  Health state is persisted to the `integration_health_states` table so it
  survives process restarts.

  ## Required Database Indexes

  For optimal duplicate job detection performance on large installations:

      CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_oban_jobs_args_gin
        ON oban_jobs USING gin (args);

  This GIN index supports JSONB field queries used for duplicate detection.
  Without it, queries may be slow on systems with thousands of pending jobs.
  """

  @behaviour Tymeslot.Integrations.HealthCheck.HealthCheckBehaviour

  require Logger

  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Integrations.Shared.IntegrationTypes
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Repo

  alias Tymeslot.Integrations.HealthCheck.{
    Assessor,
    Attention,
    ErrorAnalysis,
    Monitor,
    ResponseHandler,
    UserRecovery
  }

  # Type definitions
  @type health_status :: Monitor.health_status()
  @type integration_type :: Monitor.integration_type()
  @type health_state :: Monitor.health_state()

  # Client API

  @doc """
  Performs a single health check for an integration.
  Called by `IntegrationHealthWorker`, so checks run concurrently, one job each.

  ## Orchestration Flow

  1. Fetch integration from database
  2. Get current health state from Monitor (DB-backed)
  3. Use Assessor to test the integration
  4. Use ErrorAnalysis to classify results
  5. Update health state via Monitor
  6. Detect transitions via Monitor
  7. Persist new state to DB via Monitor
  8. Respond via ResponseHandler: flag a permanent auth failure for
     reconnection, then handle the transition
  """
  @impl Tymeslot.Integrations.HealthCheck.HealthCheckBehaviour
  @spec perform_single_check(integration_type(), integer()) :: :ok | {:error, any()}
  def perform_single_check(type, integration_id) do
    Logger.debug("Performing single health check", type: type, id: integration_id)
    orchestrate_health_check(type, integration_id)
  end

  @doc """
  The unhealthy health states of a user's active integrations, by kind and
  then integration id: what the dashboard's badges and attention list read.
  An integration absent from its map is not unhealthy.
  """
  @spec health_states_for_user(integer()) :: %{
          calendar: %{integer() => health_state()},
          video: %{integer() => health_state()}
        }
  def health_states_for_user(user_id) do
    grouped =
      user_id
      |> IntegrationHealthStateQueries.list_unhealthy_for_user()
      |> Enum.group_by(& &1.integration_type)

    Map.new(IntegrationTypes.kinds(), fn kind ->
      records = Map.get(grouped, kind, [])
      {kind, Map.new(records, &{&1.integration_id, Monitor.from_db_record(&1)})}
    end)
  end

  @doc """
  The consecutive failed sync cycles of a user's integrations of `kind`, by
  integration id (see `record_sync_failure/2`). One with none is absent.
  """
  @spec sync_failure_counts(IntegrationTypes.kind(), integer()) :: %{integer() => pos_integer()}
  defdelegate sync_failure_counts(kind, user_id), to: IntegrationHealthStateQueries

  @doc """
  Whether an integration needs its owner's attention; see
  `Attention.attention_status/2`.
  """
  @spec attention_status(map(), health_state() | nil) ::
          :paused | :needs_reauth | :unhealthy | :ok
  defdelegate attention_status(integration, health), to: Attention

  @doc """
  Resets the integration's health after its owner supplied fresh credentials
  or reactivated it; see `UserRecovery.mark_user_recovered/2`.
  """
  @spec mark_user_recovered(integration_type(), integer()) :: :ok
  defdelegate mark_user_recovered(type, integration_id), to: UserRecovery

  @doc """
  Records that one sync cycle for this integration completed, ending whatever
  streak of failed cycles `record_sync_failure/2` had been building.

  It clears the streak counter and nothing else. One successful cycle says the
  streak has ended; it does not say the outage has, and the two are different
  claims for a server that refuses most syncs while answering the occasional
  one. Resetting the whole row here would restart the 48-hour notification
  clock on every such success, so the badge would flap and the owner would
  never be told. Declaring the integration healthy again is left to the probe's
  flap-protected recovery path, which is also what clears
  `became_unhealthy_at`; see
  `IntegrationHealthStateQueries.clear_sync_failures/2`.

  Unlike `mark_user_recovered/2`, this does not enqueue a probe: the scheduled
  one will arrive on its own, and a sync cycle is not the owner waiting on an
  answer.

  Idempotent and safe to call when no row exists.
  """
  @spec mark_synced_successfully(integration_type(), integer()) :: :ok
  def mark_synced_successfully(type, integration_id) do
    IntegrationHealthStateQueries.clear_sync_failures(type, integration_id)
    :ok
  end

  @doc """
  Records that a sync cycle ended with the server rejecting the stored
  credentials, or access to the booking calendar, and returns how many
  consecutive cycles have now done so. `:cause` says which of the two it was,
  and a change of it starts the count again; a cycle within
  `:apart_seconds` of the last one counted is not counted.

  A separate streak from the one `record_sync_failure/2` keeps, because it
  answers a narrower question: not whether the integration is syncing, but
  whether the rejection is lasting enough to believe. Any cycle that ends
  otherwise breaks it (`clear_credential_rejections/2`), and so does the owner
  reconnecting (`mark_user_recovered/2`).
  """
  @spec record_credential_rejection(integration_type(), map(),
          cause: IntegrationHealthStateSchema.rejection_cause(),
          apart_seconds: non_neg_integer()
        ) :: pos_integer()
  def record_credential_rejection(type, %{id: integration_id, user_id: user_id}, opts) do
    IntegrationHealthStateQueries.record_credential_rejection(
      type,
      integration_id,
      user_id,
      Keyword.fetch!(opts, :cause),
      Keyword.fetch!(opts, :apart_seconds)
    )
  end

  @doc """
  Breaks the streak `record_credential_rejection/3` counts. Idempotent and
  safe to call when no row exists.
  """
  @spec clear_credential_rejections(integration_type(), integer()) :: :ok
  def clear_credential_rejections(type, integration_id) do
    IntegrationHealthStateQueries.clear_credential_rejections(type, integration_id)
    :ok
  end

  @doc """
  Records that one sync cycle for this integration failed.

  A sync failure is the only evidence some outages produce. The scheduled
  probe and a sync do not issue the same request — for CalDAV the probe
  PROPFINDs the calendar collection while sync issues a REPORT against it —
  and a server can answer one while refusing the other. When that happens the
  probe is honestly healthy and the integration silently stops syncing, with
  a green badge and no alert.

  Feeding the failure into the same pipeline the probe uses means a streak of
  them raises the badge and the 48-hour notification, and for a calendar whose
  availability is read from what the sync stores, the auto-pause too
  (`HealthCheck.AutoPause`), without touching the deliberate decision that a single failed cycle is not
  worth retrying to exhaustion or paging an operator over. The streak is
  cleared by the successful sync that follows, via
  `mark_synced_successfully/2`.

  Safe to call for any failure reason: reasons that already flag the
  integration for reconnection simply reach the badge by two routes.
  """
  @spec record_sync_failure(integration_type(), map()) :: :ok
  def record_sync_failure(type, integration) do
    {:ok, {old_health_state, new_health_state}} =
      Repo.transaction(fn ->
        old_health_state = Monitor.get_state_for_update(type, integration.id, integration.user_id)
        new_health_state = Monitor.record_sync_failure(old_health_state)
        Monitor.put_sync_state(type, integration.id, new_health_state)
        {old_health_state, new_health_state}
      end)

    transition = Monitor.detect_transition(old_health_state, new_health_state)
    ResponseHandler.handle_transition(type, integration, transition, new_health_state)

    :ok
  end

  # Private Functions — Orchestration Logic

  @spec orchestrate_health_check(integration_type(), integer()) :: :ok | {:error, any()}
  defp orchestrate_health_check(type, id) do
    case IntegrationTypes.queries(type).get(id) do
      {:ok, %{is_active: false}} ->
        Logger.debug("Skipping health check for deactivated integration",
          type: type,
          integration_id: id
        )

        :ok

      # Paused by the system: what a probe finds changes nothing until the
      # owner acts.
      {:ok, %{paused_by_system_at: %DateTime{}}} ->
        Logger.debug("Skipping health check for integration paused by the system",
          type: type,
          integration_id: id
        )

        :ok

      {:ok, integration} ->
        # Step 2: Use Assessor to test the integration
        {check_result, _duration} = Assessor.assess(type, integration)

        case check_result do
          {:error, {:rate_limited, _message}} ->
            # `ConnectionProbe` refused to even attempt the probe — a
            # background scope is unmetered by construction, so this should
            # be unreachable in practice, but a probe that never ran is not
            # a probe that failed: never touch health state, backoff, or
            # failure counters for it.
            Logger.info("Skipping health state update for rate-limited probe",
              type: type,
              integration_id: id
            )

            :ok

          {:error, :circuit_open} ->
            # The breaker refused the probe because the server had already been
            # failing. Nothing was sent, so nothing was learnt about this
            # integration; the next sweep checks it again.
            Logger.info("Skipping health state update for a probe the circuit breaker refused",
              type: type,
              integration_id: id
            )

            :ok

          _other ->
            settle_probe(type, id, integration, check_result)
        end

      {:error, :not_found} ->
        :ok

      {:error, :requires_reencryption, integration} ->
        ReauthHandling.flag(type, integration)
        :ok
    end
  end

  # The provider refused this deployment's own OAuth app, so the probe learnt
  # nothing about the integration, whose grant may be fine. Counted, it would
  # email every owner that their integration is unhealthy and in the end pause
  # it; left alone, the integration is as it was once the app is fixed.
  defp settle_probe(type, id, integration, {:error, reason} = check_result) do
    if BreakerOutcome.client_rejected?(reason) do
      Logger.info("Skipping health state update for a probe the OAuth app was refused for",
        type: type,
        integration_id: id
      )

      :ok
    else
      update_health_state(type, id, integration, check_result)
    end
  end

  defp settle_probe(type, id, integration, check_result),
    do: update_health_state(type, id, integration, check_result)

  # Steps 1, 3-8 of the orchestration flow described in the moduledoc, run
  # for every check result that says something about the integration (see
  # `orchestrate_health_check/2` and `settle_probe/4`).
  @spec update_health_state(integration_type(), integer(), map(), {:ok, any()} | {:error, any()}) ::
          :ok | {:error, any()}
  defp update_health_state(type, id, integration, check_result) do
    # Steps 1, 3, 4 and 6 under the row lock, so a sync of the same
    # integration cannot write between this read and this write (see
    # `Monitor.get_state_for_update/3`): read the current health state
    # (creating a default record if absent), classify the result, fold it in,
    # and persist.
    {:ok, {old_health_state, new_health_state}} =
      Repo.transaction(fn ->
        old_health_state = Monitor.get_state_for_update(type, id, integration.user_id)

        analyzed_result =
          ErrorAnalysis.analyze(check_result, old_health_state,
            type: type,
            integration_id: id,
            provider: integration.provider
          )

        new_health_state = Monitor.update_health(old_health_state, analyzed_result)
        Monitor.put_state(type, id, new_health_state)
        {old_health_state, new_health_state}
      end)

    # Step 5: Detect status transition
    transition = Monitor.detect_transition(old_health_state, new_health_state)

    # Steps 7-8: Fast-path immediate reauth + notification on permanent auth
    # failures (e.g. Google `invalid_grant`), which cannot recover without user
    # action, then the transition (logging, user notification after 48h). The
    # fast-path runs first so the transition sees a freshly flagged integration
    # and does not send the unhealthy email on top of the reauth one.
    ResponseHandler.handle_check_result(
      type,
      integration,
      transition,
      new_health_state,
      check_result
    )

    case check_result do
      {:error, _reason} = error -> error
      _ok -> :ok
    end
  end
end
