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

  test "attach_handler/2 runs in the emitting process, for the test's own processes only" do
    test_pid = self()

    TelemetryCapture.attach_handler([@event], fn event, _measurements, %{probe: probe} ->
      send(test_pid, {:ran, event, probe, self()})
    end)

    :telemetry.execute(@event, %{}, %{probe: :test_process})
    task = Task.async(fn -> :telemetry.execute(@event, %{}, %{probe: :own_task}) end)
    Task.await(task)

    {foreign, monitor} =
      spawn_monitor(fn -> :telemetry.execute(@event, %{}, %{probe: :foreign}) end)

    assert_receive {:DOWN, ^monitor, :process, ^foreign, :normal}

    assert_received {:ran, @event, :test_process, ^test_pid}
    task_pid = task.pid
    assert_received {:ran, @event, :own_task, ^task_pid}
    refute_received {:ran, @event, :foreign, _pid}
  end

  test "attach_handler/2 returns an id that detaches the handler" do
    test_pid = self()
    id = TelemetryCapture.attach_handler([@event], fn _e, _m, _md -> send(test_pid, :ran) end)

    assert :telemetry.detach(id) == :ok

    :telemetry.execute(@event, %{}, %{})
    refute_received :ran
  end
end
