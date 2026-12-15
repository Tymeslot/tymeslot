defmodule Tymeslot.Integrations.HealthCheck.UserRecovery do
  @moduledoc """
  Records that an integration's owner has produced an unambiguous success
  signal: fresh credentials or a reactivation.

  The calendar and video contexts call this directly when they store such a
  change. It sits apart from `Tymeslot.Integrations.HealthCheck` because that
  module runs the probes, and a probe loads integrations through both
  contexts.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Workers.IntegrationHealthWorker

  @doc """
  Treats the integration as healthy without waiting for the next scheduled
  probe.

  Resets the health row to a healthy baseline and enqueues an immediate
  verification probe with no jitter so the state is reconciled with reality
  within seconds. Use `HealthCheck.mark_synced_successfully/2` instead when
  the signal is a successful sync: a sync is the integration's own periodic
  work rather than a deliberate act by its owner, so it clears the failed-sync
  streak without declaring the integration recovered.

  Idempotent and safe to call when no row exists.
  """
  @spec mark_user_recovered(Monitor.integration_type(), integer()) :: :ok
  def mark_user_recovered(type, integration_id) do
    IntegrationHealthStateQueries.reset(type, integration_id)

    result =
      %{"type" => Atom.to_string(type), "integration_id" => integration_id}
      |> IntegrationHealthWorker.new()
      |> Oban.insert()

    case result do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue immediate verification probe after user recovery",
          integration_type: type,
          integration_id: integration_id,
          reason: LogFormat.reason(reason)
        )

        :ok
    end
  end
end
