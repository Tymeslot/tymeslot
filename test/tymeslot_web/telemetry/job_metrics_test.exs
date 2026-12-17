defmodule TymeslotWeb.Telemetry.JobMetricsTest do
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag :unit

  alias TymeslotWeb.Telemetry.JobMetrics

  defp metric(name), do: Enum.find(JobMetrics.metrics(), &(&1.name == name))

  defp job, do: %Oban.Job{queue: "emails", worker: "Tymeslot.Workers.EmailWorker"}

  test "a job that returned is counted by queue, worker and how it ended" do
    metric = metric([:oban, :job, :stop, :count])

    assert metric.tags == [:queue, :worker, :state]

    assert metric.tag_values.(%{job: job(), state: :snoozed}) ==
             %{queue: "emails", worker: "Tymeslot.Workers.EmailWorker", state: :snoozed}
  end

  test "a job that failed is counted by how it failed" do
    metric = metric([:oban, :job, :exception, :count])

    assert metric.tags == [:queue, :worker, :state, :kind]

    assert metric.tag_values.(%{
             job: job(),
             state: :failure,
             kind: :error,
             reason: %RuntimeError{}
           }) ==
             %{
               queue: "emails",
               worker: "Tymeslot.Workers.EmailWorker",
               state: :failure,
               kind: :error
             }
  end

  test "the time a failing job ran is measured too" do
    assert %{tags: [:queue, :worker]} = metric([:oban, :job, :exception, :duration])
  end

  test "a failing maintenance plugin is counted by plugin" do
    metric = metric([:oban, :plugin, :exception, :count])

    assert metric.tag_values.(%{plugin: Oban.Plugins.Pruner}) == %{plugin: "Oban.Plugins.Pruner"}
  end
end
