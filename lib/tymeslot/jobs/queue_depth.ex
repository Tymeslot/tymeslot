defmodule Tymeslot.Jobs.QueueDepth do
  @moduledoc """
  Polls how many jobs wait in each Oban queue, and emits the counts as
  `[:tymeslot, :jobs, :queue_depth]`, one event per queue with its
  `:queue` in the metadata and a count per state (`:available`,
  `:scheduled`, `:retryable`, `:executing`).

  Oban's own events only describe jobs that run, so a queue that has stopped
  draining shows up here first: its available count climbs while the job
  metrics go quiet. Every running queue is reported on every poll, with zeros
  for an empty one, so a drained queue's last value falls back to zero.

  Started after Oban in the supervision tree, and not in the test suite, whose
  sandboxed Repo a poller cannot query.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs.ObanJobQueries

  @event [:tymeslot, :jobs, :queue_depth]
  @states [:available, :scheduled, :retryable, :executing]
  @period :timer.seconds(30)

  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg) do
    :telemetry_poller.child_spec(
      name: __MODULE__,
      measurements: [{__MODULE__, :measure, []}],
      period: @period
    )
  end

  @doc """
  Emits one `[:tymeslot, :jobs, :queue_depth]` event per configured queue.

  A poll that fails is logged and skipped, never raised: `:telemetry_poller`
  drops a measurement that raises for the rest of the node's life, so a
  single pool timeout or database restart would end the counts for good.
  """
  @spec measure() :: :ok
  def measure do
    counts = ObanJobQueries.count_by_queue_and_state(@states)

    Enum.each(queues(counts), fn queue ->
      measurements = Map.new(@states, &{&1, Map.get(counts, {queue, &1}, 0)})
      :telemetry.execute(@event, measurements, %{queue: queue})
    end)
  rescue
    exception ->
      Logger.warning("Job queue depth poll failed; the next poll retries",
        reason: LogFormat.reason(exception)
      )

      :ok
  end

  # The running queues, and any other queue that holds jobs: one a deployment
  # no longer runs still has its backlog to show.
  defp queues(counts) do
    configured = Enum.map(Oban.config().queues, fn {queue, _opts} -> to_string(queue) end)
    holding = Enum.map(Map.keys(counts), fn {queue, _state} -> queue end)

    Enum.uniq(configured ++ holding)
  end
end
