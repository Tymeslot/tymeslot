defmodule Tymeslot.Test.TelemetryCaptureTest do
  use ExUnit.Case, async: true

  alias Tymeslot.Test.TelemetryCapture

  @moduletag :dev_support

  @event [:tymeslot, :telemetry_capture_test, :probe]

  test "forwards what the test's own processes emit and nothing else" do
    ref = TelemetryCapture.attach([@event])

    :telemetry.execute(@event, %{}, %{probe: :test_process})
    Task.await(Task.async(fn -> :telemetry.execute(@event, %{}, %{probe: :own_task}) end))

    # A bare spawn records no `$callers`, so the process belongs to no test.
    {foreign, monitor} =
      spawn_monitor(fn -> :telemetry.execute(@event, %{}, %{probe: :foreign}) end)

    assert_receive {:DOWN, ^monitor, :process, ^foreign, :normal}

    assert_received {@event, ^ref, %{}, %{probe: :test_process}}
    assert_received {@event, ^ref, %{}, %{probe: :own_task}}
    refute_received {@event, ^ref, %{}, %{probe: :foreign}}
  end
end
