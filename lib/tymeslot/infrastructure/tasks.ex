defmodule Tymeslot.Infrastructure.Tasks do
  @moduledoc """
  Spawns tasks that carry their caller's context.

  A task is a new process, and a new process starts with no Logger metadata
  and no ErrorTracker context: its log lines lose the `correlation_id` that
  ties them to the request or job that started it, and a crash in it is
  recorded with no user, request or job attached. Each function here mirrors
  the `Task` or `Task.Supervisor` function of the same name, capturing the
  caller's context with `ErrorTracking.capture_context/0`, its Gettext locale,
  its form of address (`Tymeslot.AddressForm`) and its `$callers` chain, and
  restoring all four in the task before the task's function runs.

  `$callers` names the processes that caused this one: the caller, then its
  own callers. `Task` sets it for a task the caller spawns itself; restoring it
  matters for a function run by a server on the caller's behalf
  (`with_context/1`), whose process would otherwise name the server instead.
  Tooling that follows the chain then finds the right owner: the SQL sandbox's
  connection, a test's Mox stubs, and `Tymeslot.ProcessScope`.

  Every task in the application is spawned through this module;
  `CredoChecks.TaskSpawnBoundary` flags a direct `Task` or `Task.Supervisor`
  spawn anywhere else under `lib/`, and a LiveView `start_async` whose
  function is not wrapped in `with_context/1`. Awaiting, yielding and shutting a task
  down are unchanged, so `Task.await/2`, `Task.yield/2` and `Task.shutdown/2`
  are still called directly.

  Only runtime calls to `ErrorTracking` are made here: modules across the
  application call this one, and a compile-time dependency would tie their
  recompilation to the error tracking code.
  """

  alias Tymeslot.AddressForm
  alias Tymeslot.Infrastructure.ErrorTracking

  @doc "`Task.async/1`, carrying the caller's context."
  @spec async((-> any())) :: Task.t()
  def async(fun) when is_function(fun, 0), do: Task.async(with_caller_context(fun))

  @doc "`Task.start/1`, carrying the caller's context."
  @spec start((-> any())) :: {:ok, pid()}
  def start(fun) when is_function(fun, 0), do: Task.start(with_caller_context(fun))

  @doc """
  Returns `fun` wrapped to run with the caller's context, for a process this
  module does not spawn: a LiveView's `start_async/3`, or a server that runs
  a function on behalf of the process that handed it over. The context is
  captured here, in the caller, not where the function eventually runs.
  """
  @spec with_context((-> result)) :: (-> result) when result: var
  def with_context(fun) when is_function(fun, 0), do: with_caller_context(fun)

  @doc "`Task.Supervisor.async/2`, carrying the caller's context."
  @spec async(Supervisor.supervisor(), (-> any())) :: Task.t()
  def async(supervisor, fun) when is_function(fun, 0),
    do: Task.Supervisor.async(supervisor, with_caller_context(fun))

  @doc "`Task.Supervisor.async_nolink/2`, carrying the caller's context."
  @spec async_nolink(Supervisor.supervisor(), (-> any())) :: Task.t()
  def async_nolink(supervisor, fun) when is_function(fun, 0),
    do: Task.Supervisor.async_nolink(supervisor, with_caller_context(fun))

  @doc """
  Runs `fun` in a task under `supervisor` whose heap may grow to `max_bytes`,
  and waits for it: `{:ok, result}`, or `{:error, :out_of_memory}` when `fun`
  went past that and was killed. What `fun` raises, exits with or throws, the
  caller does. For work on content from outside, whose cost is not known until
  it is done.

  `timeout:` also bounds how long `fun` may take, in milliseconds: past it `fun`
  is killed, and the answer is `{:error, :timeout}`. The limit holds as well when
  the caller dies while it waits, though `fun` is then stopped a moment later.

  The limit is checked at each garbage collection and counts the copy the
  collection makes, so `fun` can hold about half of it for good. Binaries over
  64 bytes live outside the heap and are not counted.
  """
  @spec run_within_heap(Supervisor.supervisor(), pos_integer(), (-> result), keyword()) ::
          {:ok, result} | {:error, :out_of_memory | :timeout}
        when result: term()
  def run_within_heap(supervisor, max_bytes, fun, opts \\ []) when is_function(fun, 0) do
    limit = %{
      size: div(max_bytes, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false
    }

    timeout = Keyword.get(opts, :timeout, :infinity)

    task =
      async_nolink(supervisor, fn ->
        Process.flag(:max_heap_size, limit)
        stop_after(timeout)

        try do
          {:returned, fun.()}
        catch
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:returned, result}} -> {:ok, result}
      {:ok, {:raised, kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
      nil -> {:error, :timeout}
      {:exit, :killed} -> {:error, :out_of_memory}
      {:exit, reason} -> exit(reason)
    end
  end

  # The caller stops the task at its limit, so this is for one whose caller has
  # died. It comes later than the caller's, which would otherwise find the task
  # killed and take it for one that outgrew its heap.
  @orphan_grace_ms 1_000

  defp stop_after(:infinity), do: :ok

  defp stop_after(timeout) do
    {:ok, _timer} = :timer.kill_after(timeout + @orphan_grace_ms)
    :ok
  end

  @doc "`Task.Supervisor.start_child/2`, carrying the caller's context."
  @spec start_child(Supervisor.supervisor(), (-> any())) :: DynamicSupervisor.on_start_child()
  def start_child(supervisor, fun) when is_function(fun, 0),
    do: Task.Supervisor.start_child(supervisor, with_caller_context(fun))

  @doc "`Task.async_stream/3`, carrying the caller's context into every task."
  @spec async_stream(Enumerable.t(), (term() -> term()), keyword()) :: Enumerable.t()
  def async_stream(enumerable, fun, options \\ []) when is_function(fun, 1),
    do: Task.async_stream(enumerable, with_caller_context(fun), options)

  @doc "`Task.Supervisor.async_stream_nolink/4`, carrying the caller's context into every task."
  @spec async_stream_nolink(
          Supervisor.supervisor(),
          Enumerable.t(),
          (term() -> term()),
          keyword()
        ) ::
          Enumerable.t()
  def async_stream_nolink(supervisor, enumerable, fun, options \\ []) when is_function(fun, 1),
    do:
      Task.Supervisor.async_stream_nolink(
        supervisor,
        enumerable,
        with_caller_context(fun),
        options
      )

  # Captured here, in the caller; restored in the task. The Gettext locale and
  # the form of address are process state too, so text a task builds (a
  # refusal, a flash) is in the caller's language and form rather than the
  # defaults.
  defp with_caller_context(fun) when is_function(fun, 0) do
    context = capture()

    fn ->
      restore(context)
      fun.()
    end
  end

  defp with_caller_context(fun) when is_function(fun, 1) do
    context = capture()

    fn element ->
      restore(context)
      fun.(element)
    end
  end

  defp capture do
    {ErrorTracking.capture_context(), Gettext.get_locale(TymeslotWeb.Gettext),
     AddressForm.current(), [self() | Process.get(:"$callers", [])]}
  end

  defp restore({error_context, locale, address_form, callers}) do
    ErrorTracking.restore_context(error_context)
    Gettext.put_locale(TymeslotWeb.Gettext, locale)
    AddressForm.put(address_form)
    Process.put(:"$callers", callers)
  end
end
