defmodule TymeslotWeb.Telemetry.JobMetrics do
  @moduledoc """
  Oban jobs, and the queue depths `Tymeslot.Jobs.QueueDepth` polls.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      [
        summary("oban.job.stop.duration",
          tags: [:queue, :worker],
          tag_values: &job_tags/1,
          unit: {:native, :millisecond}
        ),
        summary("oban.job.stop.queue_time",
          tags: [:queue],
          tag_values: &job_tags/1,
          unit: {:native, :millisecond},
          description: "Wait between a job becoming available and starting"
        ),
        counter("oban.job.stop.count",
          tags: [:queue, :worker, :state],
          tag_values: &job_tags/1,
          description:
            "Job runs that returned: finished (success), cancelled, discarded or snoozed. " <>
              "A run that failed arrives as an exception, counted below"
        ),
        counter("oban.job.exception.count",
          tags: [:queue, :worker, :state, :kind],
          tag_values: &exception_tags/1,
          description: "Job runs that failed, by how: returned an error, raised, exited or threw"
        ),
        summary("oban.job.exception.duration",
          tags: [:queue, :worker],
          tag_values: &job_tags/1,
          unit: {:native, :millisecond},
          description: "Time a failing job ran before it failed"
        ),
        counter("oban.plugin.exception.count",
          tags: [:plugin],
          tag_values: &plugin_tags/1,
          description: "Failures of Oban's own maintenance plugins (pruning, rescuing, cron)"
        ),
        last_value("tymeslot.jobs.queue_depth.available", tags: [:queue]),
        last_value("tymeslot.jobs.queue_depth.scheduled", tags: [:queue]),
        last_value("tymeslot.jobs.queue_depth.retryable", tags: [:queue]),
        last_value("tymeslot.jobs.queue_depth.executing", tags: [:queue])
      ],
      "jobs"
    )
  end

  defp job_tags(%{job: job} = metadata),
    do: %{queue: job.queue, worker: job.worker, state: Map.get(metadata, :state)}

  defp exception_tags(%{job: job} = metadata) do
    %{
      queue: job.queue,
      worker: job.worker,
      state: Map.get(metadata, :state),
      kind: Map.get(metadata, :kind)
    }
  end

  defp plugin_tags(metadata), do: %{plugin: inspect(Map.get(metadata, :plugin))}
end
