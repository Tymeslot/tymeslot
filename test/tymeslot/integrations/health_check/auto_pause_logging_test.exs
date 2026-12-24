defmodule Tymeslot.Integrations.HealthCheck.AutoPauseLoggingTest do
  # Lowers the global Logger level to read an info line.
  use Tymeslot.DataCase, async: false

  @moduletag :integrations
  @moduletag sync: :logger

  alias Tymeslot.Integrations.HealthCheck.AutoPause
  alias Tymeslot.Test.LogCapture

  test "the run summary names the configured hard-failure limit as a threshold" do
    LogCapture.attach(logger_level: :info, scope: :test)

    assert :ok = AutoPause.run()

    %{meta: meta} = LogCapture.await_log("Integration auto-pause pass complete")
    assert meta.hard_failure_threshold == 168
    refute Map.has_key?(meta, :hard_failure_count)
  end
end
