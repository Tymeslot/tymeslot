defmodule Tymeslot.Integrations.HealthCheck.Monitor do
  @moduledoc """
  Domain: Health State Tracking & Status Intelligence

  Tracks integration health over time and determines status transitions.
  Provides intelligence about when integrations move between healthy,
  degraded, and unhealthy states.

  Health state is persisted to the `integration_health_states` table so
  that tracking survives process restarts.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries

  alias Tymeslot.Integrations.HealthCheck.ErrorAnalysis
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema

  @failure_threshold 3
  @recovery_threshold 2
  # Consecutive failed sync cycles after which the integration is forced
  # unhealthy regardless of what the scheduled probe says. CalDAV syncs every
  # ~15 minutes, so ten of them is roughly two and a half hours of sustained
  # failure — the same order as the probe's own three-strikes-at-30-to-60-
  # minutes, and far short of the days a silently failing sync would otherwise
  # go unnoticed.
  @default_sync_failure_threshold 10
  @max_backoff_ms :timer.hours(1)
  # On the very first transition into :unhealthy, override the standard 1 h
  # hard backoff with a quick 15-minute re-probe. This catches the common case
  # where the user fixes their integration server-side immediately after the
  # third probe fails — without the override, the badge would persist for up
  # to an hour even though the integration is already working again.
  # Subsequent failed probes while still :unhealthy revert to the 1 h cadence
  # so we don't hammer a genuinely broken server.
  @first_unhealthy_recovery_probe_ms :timer.minutes(15)

  @type health_status :: IntegrationHealthStateSchema.status()
  @type integration_type :: :calendar | :video
  @type health_state :: %{
          user_id: integer() | nil,
          failures: non_neg_integer(),
          consecutive_hard_failures: non_neg_integer(),
          consecutive_sync_failures: non_neg_integer(),
          successes: non_neg_integer(),
          last_check_at: DateTime.t() | nil,
          status: health_status(),
          backoff_ms: pos_integer(),
          last_error_class: IntegrationHealthStateSchema.error_class() | nil,
          became_unhealthy_at: DateTime.t() | nil,
          notification_sent_at: DateTime.t() | nil
        }

  @type transition ::
          {:initial_failure | :became_unhealthy | :became_healthy | :became_degraded | :no_change,
           health_status() | nil, health_status()}

  @doc """
  Creates an initial health state for a new integration.
  """
  @spec initial_state() :: health_state()
  def initial_state do
    %{
      user_id: nil,
      failures: 0,
      consecutive_hard_failures: 0,
      consecutive_sync_failures: 0,
      successes: 0,
      last_check_at: nil,
      status: :healthy,
      backoff_ms: IntegrationHealthStateSchema.check_interval_ms(),
      last_error_class: nil,
      became_unhealthy_at: nil,
      notification_sent_at: nil
    }
  end

  @doc """
  Gets the health state for an integration from the database.
  Creates a default healthy record if none exists.
  """
  @spec get_state(integration_type(), integer(), integer()) :: health_state()
  def get_state(type, integration_id, user_id) do
    case IntegrationHealthStateQueries.get_or_init(type, integration_id, user_id) do
      {:ok, record} -> from_db_record(record)
      {:error, :not_found} -> initial_state()
    end
  end

  @doc """
  `get_state/3`, with the row locked until the surrounding transaction ends;
  see `IntegrationHealthStateQueries.get_or_init_for_update/3`.
  """
  @spec get_state_for_update(integration_type(), integer(), integer()) :: health_state()
  def get_state_for_update(type, integration_id, user_id) do
    case IntegrationHealthStateQueries.get_or_init_for_update(type, integration_id, user_id) do
      {:ok, record} -> from_db_record(record)
      {:error, :not_found} -> initial_state()
    end
  end

  @doc """
  Persists the health state for an integration to the database.
  Updates the existing record (created by get_state/get_or_init) with a
  single atomic statement; a no-op if the row was deleted concurrently
  (e.g. by `Scheduler.schedule_all/1`'s orphan cleanup, or a cascading user
  deletion). `health_state.status` is dumped through the schema's
  `Ecto.Enum`, which refuses anything but its atoms, and the
  `status_must_be_known` database constraint backstops it.
  """
  @spec put_state(integration_type(), integer(), health_state()) :: {non_neg_integer(), nil}
  def put_state(type, integration_id, health_state) do
    attrs = to_db_attrs(health_state)
    IntegrationHealthStateQueries.update_fields(type, integration_id, Map.to_list(attrs))
  end

  @doc """
  Updates health state based on check result and error analysis.
  Returns the new health state.

  The probe's own verdict is never the last word: `apply_sync_failure_floor/1`
  holds the row at `:unhealthy` while periodic sync is failing in a streak, so
  a probe that passes cannot clear a badge raised by
  `record_sync_failure/1`. See that function for why the two signals disagree.
  """
  @spec update_health(health_state(), {:ok, any()} | {:error, any(), :transient | :hard}) ::
          health_state()
  def update_health(health_state, analyzed_result) do
    health_state
    |> apply_probe_result(analyzed_result)
    |> apply_sync_failure_floor()
  end

  @doc """
  Records one failed sync cycle and returns the new health state.

  Sync failures are tracked separately from probe failures because they are
  evidence the probe cannot produce. The probe PROPFINDs a collection; sync
  issues a REPORT against it. A server can answer one and refuse the other —
  Infomaniak did, 500ing every incremental REPORT for a CalDAV integration for
  eleven days while the collection answered everything else — and in that state
  the probe is honestly, uselessly healthy. Once the streak reaches
  `sync_failure_threshold/0` the row is forced `:unhealthy` so the badge and
  the 48-hour notification see the outage. `HealthCheck.AutoPause` leaves a
  calendar read live alone while its probe passes, as that one was, since its
  booking page does not depend on the sync.

  The streak is cleared by `IntegrationHealthStateQueries.clear_sync_failures/2`,
  which a successful sync reaches through
  `HealthCheck.mark_synced_successfully/2`. That clears the counter and nothing
  else: recovery of the *status*, and of `became_unhealthy_at` with it, is left
  to the probe, so the existing flap protection in `determine_status/3` still
  governs how quickly a badge clears and one lucky sync a day cannot keep
  restarting the 48-hour notification clock.

  `consecutive_hard_failures` is deliberately untouched: that counter drives
  `SyncGating`, and a remote 5xx is exactly the case where pausing sync would
  stop the integration ever discovering the server had recovered.
  """
  @spec record_sync_failure(health_state()) :: health_state()
  def record_sync_failure(health_state) do
    apply_sync_failure_floor(%{
      health_state
      | consecutive_sync_failures: health_state.consecutive_sync_failures + 1
    })
  end

  @doc """
  Consecutive failed sync cycles after which an integration is forced
  `:unhealthy`. Configurable via `:sync_failure_unhealthy_threshold` for tests.
  """
  @spec sync_failure_threshold() :: pos_integer()
  def sync_failure_threshold do
    AppEnv.get_env(
      :tymeslot,
      :sync_failure_unhealthy_threshold,
      @default_sync_failure_threshold
    )
  end

  @doc """
  Persists the sync-failure streak, and the status it may have forced, for an
  integration.

  Writes only the fields a sync outcome owns rather than going through
  `put_state/3`: the streak always, and the status (with
  `became_unhealthy_at`) only when the streak has reached
  `sync_failure_threshold/0` and so forces it. A sync below the threshold
  says nothing about the status, and writing back the one it read would
  undo a recovery the probe recorded in between, bringing back an unhealthy
  status and the old `became_unhealthy_at` that the 48-hour notification
  reads.
  """
  @spec put_sync_state(integration_type(), integer(), health_state()) ::
          {non_neg_integer(), nil}
  def put_sync_state(type, integration_id, health_state) do
    IntegrationHealthStateQueries.update_fields(
      type,
      integration_id,
      [consecutive_sync_failures: health_state.consecutive_sync_failures] ++
        forced_status_fields(health_state)
    )
  end

  defp forced_status_fields(health_state) do
    if health_state.consecutive_sync_failures >= sync_failure_threshold(),
      do: [
        status: health_state.status,
        became_unhealthy_at: health_state.became_unhealthy_at
      ],
      else: []
  end

  # A streak of failing syncs outranks a passing probe: the probe tests a
  # request the failing one is not. Nothing here lowers a status — a streak
  # that has ended simply stops raising one, and the next probe reconciles.
  defp apply_sync_failure_floor(health_state) do
    if health_state.consecutive_sync_failures >= sync_failure_threshold() do
      %{
        health_state
        | status: :unhealthy,
          became_unhealthy_at: health_state.became_unhealthy_at || Clock.utc_now()
      }
    else
      health_state
    end
  end

  defp apply_probe_result(health_state, {:ok, _check_result}) do
    %{
      health_state
      | failures: 0,
        consecutive_hard_failures: 0,
        successes: health_state.successes + 1,
        last_check_at: Clock.utc_now(),
        status: determine_status(0, health_state.successes + 1, health_state.status),
        backoff_ms: IntegrationHealthStateSchema.check_interval_ms(),
        last_error_class: nil
    }
  end

  defp apply_probe_result(health_state, {:error, _error_reason, :transient}) do
    new_backoff = ErrorAnalysis.calculate_next_backoff(health_state, :transient)

    # When backoff has reached max, the same transient error has persisted across
    # multiple checks (e.g. econnrefused for over an hour). Start incrementing
    # the failure counter so the integration eventually reaches :unhealthy and
    # triggers the 48h user notification.
    if health_state.backoff_ms >= @max_backoff_ms do
      failures = health_state.failures + 1
      new_status = determine_status(failures, 0, health_state.status)

      became_unhealthy_at =
        if new_status == :unhealthy and is_nil(health_state.became_unhealthy_at),
          do: Clock.utc_now(),
          else: health_state.became_unhealthy_at

      %{
        health_state
        | failures: failures,
          consecutive_hard_failures: 0,
          successes: 0,
          last_check_at: Clock.utc_now(),
          status: new_status,
          backoff_ms: new_backoff,
          last_error_class: :transient,
          became_unhealthy_at: became_unhealthy_at
      }
    else
      %{
        health_state
        | consecutive_hard_failures: 0,
          last_check_at: Clock.utc_now(),
          backoff_ms: new_backoff,
          last_error_class: :transient
      }
    end
  end

  defp apply_probe_result(health_state, {:error, _error_reason, :hard}) do
    failures = health_state.failures + 1
    consecutive_hard_failures = health_state.consecutive_hard_failures + 1
    new_status = determine_status(failures, 0, health_state.status)
    just_became_unhealthy? = new_status == :unhealthy and health_state.status != :unhealthy

    new_backoff =
      if just_became_unhealthy? do
        @first_unhealthy_recovery_probe_ms
      else
        ErrorAnalysis.calculate_next_backoff(health_state, :hard)
      end

    became_unhealthy_at =
      if new_status == :unhealthy and is_nil(health_state.became_unhealthy_at),
        do: Clock.utc_now(),
        else: health_state.became_unhealthy_at

    %{
      health_state
      | failures: failures,
        consecutive_hard_failures: consecutive_hard_failures,
        successes: 0,
        last_check_at: Clock.utc_now(),
        status: new_status,
        backoff_ms: new_backoff,
        last_error_class: :hard,
        became_unhealthy_at: became_unhealthy_at
    }
  end

  @doc """
  Whether the probe itself is failing, as opposed to an integration held
  `:unhealthy` by a streak of failed syncs, or still recovering, while its
  probe passes: any passing probe zeroes `failures`.
  """
  @spec probe_failing?(%{:failures => non_neg_integer(), optional(atom()) => term()}) ::
          boolean()
  def probe_failing?(%{failures: failures}), do: failures >= @failure_threshold

  @doc """
  Determines the health status from the failure and success counts and the
  status the integration held before this probe.

  `previous_status` is what separates "recovering" from "never broken". The
  recovery threshold is flap protection: it stops an integration that has been
  failing from being declared healthy again on one lucky probe. It is not a
  probation period for integrations that have never failed, so a healthy
  integration whose probe succeeds stays healthy immediately.
  """
  @spec determine_status(non_neg_integer(), non_neg_integer(), health_status()) :: health_status()
  def determine_status(failures, _successes, _previous) when failures >= @failure_threshold,
    do: :unhealthy

  def determine_status(failures, _successes, _previous) when failures > 0, do: :degraded
  def determine_status(_failures, _successes, :healthy), do: :healthy

  def determine_status(_failures, successes, _previous) when successes >= @recovery_threshold,
    do: :healthy

  def determine_status(_failures, _successes, _previous), do: :degraded

  @doc """
  Detects transitions between health states.
  Returns a tuple describing the transition type and old/new status.
  """
  @spec detect_transition(health_state(), health_state()) :: transition()
  def detect_transition(old_state, new_state) do
    case {old_state.last_check_at, old_state.status, new_state.status} do
      # Initial check that fails
      {nil, _old_status, :unhealthy} ->
        {:initial_failure, nil, :unhealthy}

      # Initial check that's healthy or degraded (no action needed)
      {nil, _old_status, status} when status != :unhealthy ->
        {:no_change, nil, status}

      # Transition to unhealthy
      {_last_check_at, old, :unhealthy} when old != :unhealthy ->
        {:became_unhealthy, old, :unhealthy}

      # Recovery to healthy (from unhealthy or degraded)
      {_last_check_at, old, :healthy} when old in [:unhealthy, :degraded] ->
        {:became_healthy, old, :healthy}

      # Degradation from healthy
      {_last_check_at, :healthy, :degraded} ->
        {:became_degraded, :healthy, :degraded}

      # No significant transition
      _other ->
        {:no_change, old_state.status, new_state.status}
    end
  end

  @doc """
  Converts a database record into a health_state map with atom values.
  """
  @spec from_db_record(IntegrationHealthStateSchema.t()) :: health_state()
  def from_db_record(%IntegrationHealthStateSchema{} = record) do
    %{
      user_id: record.user_id,
      failures: record.failures,
      consecutive_hard_failures: record.consecutive_hard_failures,
      consecutive_sync_failures: record.consecutive_sync_failures,
      successes: record.successes,
      last_check_at: record.last_check_at,
      status: record.status,
      backoff_ms: record.backoff_ms,
      last_error_class: record.last_error_class,
      became_unhealthy_at: record.became_unhealthy_at,
      notification_sent_at: record.notification_sent_at
    }
  end

  # Private Functions

  # `consecutive_sync_failures` is absent by design: the probe never changes it
  # and this map is written as a whole-row update, so including it would let a
  # probe that read the row before a sync failure erase that failure's count.
  # `put_sync_state/3` is the only writer. `notification_sent_at` is absent
  # for the same reason: the probe never changes it, and the email handler
  # stamps it after the unhealthy email goes out, so writing back the value
  # the probe read would erase that stamp and the 30-day cooldown with it.
  defp to_db_attrs(health_state) do
    base = %{
      status: health_state.status,
      failures: health_state.failures,
      consecutive_hard_failures: health_state.consecutive_hard_failures,
      successes: health_state.successes,
      backoff_ms: health_state.backoff_ms,
      last_check_at: health_state.last_check_at,
      last_error_class: health_state.last_error_class,
      became_unhealthy_at: health_state.became_unhealthy_at
    }

    case health_state[:user_id] do
      nil -> base
      user_id -> Map.put(base, :user_id, user_id)
    end
  end
end
