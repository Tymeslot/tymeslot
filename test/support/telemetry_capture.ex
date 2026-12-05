defmodule Tymeslot.Test.TelemetryCapture do
  @moduledoc """
  Forwards telemetry events to the test that caused them, so an async test can
  assert on an event, or on its absence, without seeing another test's.

  A `:telemetry` handler is global: `:telemetry_test.attach_event_handlers/2`
  sends the attaching process every matching event on the node, whichever test
  emitted it. `attach/1` sends the same `{event, ref, measurements, metadata}`
  message, but only for events emitted by processes working for the calling
  test (`Tymeslot.ProcessScope`): the test process, the LiveViews it mounts and
  the tasks they start. An event emitted outside the test's caller chain (a
  named GenServer, a live Oban queue) is not forwarded. The handler is detached
  when the test exits.
  """

  alias ExUnit.Callbacks
  alias Tymeslot.ProcessScope

  @doc """
  Attaches a handler for `events` that forwards the calling test's own events
  to it, and returns the handler's ref, which every forwarded message carries.
  """
  @spec attach([:telemetry.event_name()]) :: reference()
  def attach(events) when is_list(events) do
    ref = make_ref()
    config = %{pid: self(), ref: ref, scope: ProcessScope.current()}

    :ok = :telemetry.attach_many(ref, events, &__MODULE__.handle_event/4, config)
    Callbacks.on_exit(fn -> :telemetry.detach(ref) end)

    ref
  end

  @doc false
  # Runs in the emitting process, so `ProcessScope.current/0` names the test
  # that process works for.
  @spec handle_event(:telemetry.event_name(), map(), map(), map()) :: :ok
  def handle_event(event, measurements, metadata, %{pid: pid, ref: ref, scope: scope}) do
    if ProcessScope.current() == scope, do: send(pid, {event, ref, measurements, metadata})
    :ok
  end
end
