defmodule TymeslotWeb.Telemetry.JobMetrics do
  @moduledoc """
  Oban jobs, and the queue depths `Tymeslot.Jobs.QueueDepth` polls.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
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
          tags: [:queue, :state],
          tag_values: &job_tags/1,
          description:
            "Finished jobs by outcome (success, failure, cancelled, discarded, snoozed)"
        ),
        counter("oban.job.exception.count",
          tags: [:queue, :worker],
          tag_values: &job_tags/1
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
end
