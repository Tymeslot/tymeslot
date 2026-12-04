defmodule Tymeslot.Precommit.TestDurations.Formatter do
  @moduledoc """
  An ExUnit formatter that records how long each test file took, for
  `Tymeslot.Precommit.TestDurations` to balance the next run's partitions by.

  It writes nothing unless `PRECOMMIT_TEST_DURATIONS` names a file, so it is
  inert in any run but the gate's. The file maps each test file to
  `%{"seconds" => s, "async" => bool}`: for a sync file, the wall time from its
  first module starting to its last finishing, since sync modules run alone;
  for an async file, the sum of its tests' own times, since its wall time
  overlaps with whatever ran beside it.
  """

  use GenServer

  @env_var "PRECOMMIT_TEST_DURATIONS"

  @doc "The environment variable naming the file to write."
  @spec env_var() :: String.t()
  def env_var, do: @env_var

  # ExUnit starts a formatter with its configuration as the options; the
  # `:test_durations` option is there for starting one by hand.
  @impl GenServer
  def init(opts) do
    path = Keyword.get_lazy(opts, :test_durations, fn -> System.get_env(@env_var) end)
    {:ok, %{path: path, started: %{}, files: %{}}}
  end

  @impl GenServer
  def handle_cast(_event, %{path: nil} = state), do: {:noreply, state}

  def handle_cast({:module_started, %ExUnit.TestModule{name: name}}, state) do
    {:noreply, put_in(state.started[name], System.monotonic_time(:microsecond))}
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{} = module}, state) do
    {started, started_by_module} = Map.pop(state.started, module.name)
    async? = Enum.any?(module.tests, & &1.tags[:async])

    seconds =
      cond do
        async? -> module.tests |> Enum.map(& &1.time) |> Enum.sum() |> to_seconds()
        started -> to_seconds(System.monotonic_time(:microsecond) - started)
        true -> 0.0
      end

    files =
      Map.update(
        state.files,
        relative(module.file),
        %{"seconds" => seconds, "async" => async?},
        &%{&1 | "seconds" => &1["seconds"] + seconds}
      )

    {:noreply, %{state | started: started_by_module, files: files}}
  end

  def handle_cast({:suite_finished, _times}, state) do
    File.mkdir_p!(Path.dirname(state.path))
    File.write!(state.path, JSON.encode!(state.files))
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp relative(file), do: Path.relative_to(file, File.cwd!())

  defp to_seconds(microseconds), do: Float.round(microseconds / 1_000_000, 3)
end
