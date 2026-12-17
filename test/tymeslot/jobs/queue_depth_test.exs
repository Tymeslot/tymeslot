defmodule Tymeslot.Jobs.QueueDepthTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers

  alias Ecto.Changeset
  alias Oban.Job
  alias Tymeslot.Jobs.QueueDepth
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture

  @event [:tymeslot, :jobs, :queue_depth]

  describe "measure/0" do
    test "reports each queue holding jobs, by state" do
      ref = TelemetryCapture.attach([@event])

      insert_job("emails", "available")
      insert_job("emails", "available")
      insert_job("emails", "retryable")
      insert_job("webhooks", "scheduled")
      insert_job("webhooks", "completed")

      :ok = QueueDepth.measure()

      assert_received {@event, ^ref, %{available: 2, scheduled: 0, retryable: 1, executing: 0},
                       %{queue: "emails"}}

      assert_received {@event, ^ref, %{available: 0, scheduled: 1, retryable: 0, executing: 0},
                       %{queue: "webhooks"}}
    end
  end

  describe "polling" do
    # The poller's own process holds no sandbox connection, so its first poll
    # raises inside the query, as a pool timeout would in production.
    test "keeps the measurement after a poll fails" do
      LogCapture.attach()
      start_supervised!(QueueDepth)

      LogCapture.await_log("Job queue depth poll failed")

      assert :telemetry_poller.list_measurements(QueueDepth) == [{QueueDepth, :measure, []}]
    end
  end

  defp insert_job(queue, state) do
    %{}
    |> Job.new(worker: "Tymeslot.Jobs.QueueDepthTest.Probe", queue: queue)
    |> Changeset.put_change(:state, state)
    |> Repo.insert!()
  end
end
