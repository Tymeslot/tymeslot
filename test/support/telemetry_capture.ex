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

  `attach_handler/2` is the same filter for a test that must act in the
  emitting process itself (hold it, change data under it, or read its state)
  rather than receive a message.
  """

  alias ExUnit.Callbacks
  alias Tymeslot.ProcessScope

  @doc """
  Attaches a handler for `events` that forwards the calling test's own events
  to it, and returns the handler's ref, which every forwarded message carries.
  """
  @spec attach([:telemetry.event_name()]) :: reference()
  def attach(events) when is_list(events) do
    pid = self()
    ref = make_ref()

    attach_handler(ref, events, fn event, measurements, metadata ->
      send(pid, {event, ref, measurements, metadata})
    end)
  end

  @doc """
  Attaches a handler for `events` that calls `fun` with the event, its
  measurements and its metadata, in the emitting process, for the calling
  test's own events only. Returns the handler id, for a test that detaches
  it early; otherwise it is detached when the test exits.
  """
  @spec attach_handler(
          [:telemetry.event_name()],
          (:telemetry.event_name(), map(), map() -> term())
        ) :: reference()
  def attach_handler(events, fun) when is_list(events) and is_function(fun, 3),
    do: attach_handler(make_ref(), events, fun)

  defp attach_handler(id, events, fun) do
    config = %{fun: fun, scope: ProcessScope.current()}

    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, config)
    Callbacks.on_exit(fn -> :telemetry.detach(id) end)

    id
  end

  @doc false
  # Runs in the emitting process, so `ProcessScope.current/0` names the test
  # that process works for.
  @spec handle_event(:telemetry.event_name(), map(), map(), map()) :: :ok
  def handle_event(event, measurements, metadata, %{fun: fun, scope: scope}) do
    if ProcessScope.current() == scope, do: fun.(event, measurements, metadata)
    :ok
  end
end
