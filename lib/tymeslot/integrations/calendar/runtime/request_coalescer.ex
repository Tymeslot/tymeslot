defmodule Tymeslot.Integrations.Calendar.Runtime.RequestCoalescer do
  @moduledoc """
  Coalesces identical calendar API requests to prevent duplicate calls.

  When multiple requests for the same date range occur simultaneously,
  only one API call is made and the result is shared with all waiters.

  This is NOT a cache - each unique request will hit the API.
  It only deduplicates identical concurrent requests.

  A fetch reads the calendars as they were when it started, so a request made
  after a change must not join one started before it. `detach_user/1` marks
  that point: the user's fetches in flight still answer the callers already
  waiting on them, and the next request starts a fetch of its own.
  """

  use GenServer
  require Logger

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalDAV.Base

  # Client API

  @doc """
  Starts the RequestCoalescer GenServer.
  """
  @spec start_link(Keyword.t()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Coalesces identical requests for calendar events.

  If an identical request is already in-flight, waits for its result.
  Otherwise, executes the fetch function and shares the result.
  """
  @spec coalesce(integer(), Date.t() | DateTime.t(), Date.t() | DateTime.t(), function()) ::
          {:ok, list(map())} | {:error, term()}
  def coalesce(user_id, start_date, end_date, fetch_fn) when is_function(fetch_fn, 0) do
    key = {user_id, start_date, end_date}

    # The fetch runs in a task the server starts, so it is wrapped here, in
    # the caller, to carry the caller's correlation id and error context
    # rather than the server's. Waiters that join an in-flight fetch share the
    # first caller's.
    fetch_fn = Tasks.with_context(fetch_fn)

    GenServer.call(__MODULE__, {:coalesce, key, fetch_fn}, Base.coalescer_call_timeout_ms())
  end

  @doc """
  Detaches `user_id`'s fetches in flight, so that no later request joins
  them. The callers already waiting on one still get its result.
  """
  @spec detach_user(integer()) :: :ok
  def detach_user(user_id) do
    GenServer.call(__MODULE__, {:detach_user, user_id})
  catch
    # With the server restarting there is no fetch left to join.
    :exit, {:noproc, _call} -> :ok
  end

  # Server Callbacks

  @impl GenServer
  def init(_opts) do
    # State structure: %{requests: %{key => %{task_ref: ref, task_pid: pid, waiters: [from], start_time: timestamp}}}
    # A detached request is kept under `{:detached, ref, key}`, which no caller asks for.
    {:ok, %{requests: %{}}}
  end

  @impl GenServer
  def handle_call({:coalesce, key, fetch_fn}, from, state) do
    case Map.get(state.requests, key) do
      nil ->
        # start_fetch returns %{pid: pid, ref: ref} - not a Task struct
        fetch_handle = start_fetch(key, fetch_fn)

        new_request = %{
          task_ref: fetch_handle.ref,
          task_pid: fetch_handle.pid,
          waiters: [from],
          start_time: System.monotonic_time(:millisecond)
        }

        new_state = put_in(state.requests[key], new_request)

        # Don't reply yet - we'll reply when the task completes
        {:noreply, new_state}

      %{waiters: waiters} = request ->
        updated_request = %{request | waiters: [from | waiters]}
        new_state = put_in(state.requests[key], updated_request)

        Logger.debug("Coalescing request",
          key: LogFormat.reason(key),
          waiter_count: length(waiters) + 1
        )

        {:noreply, new_state}
    end
  end

  def handle_call({:detach_user, user_id}, _from, state) do
    requests =
      Map.new(state.requests, fn
        {{^user_id, _start_date, _end_date} = key, request} ->
          {{:detached, request.task_ref, key}, request}

        other ->
          other
      end)

    {:reply, :ok, %{state | requests: requests}}
  end

  @impl GenServer
  def handle_info({ref, _result}, state) when is_reference(ref) do
    # Consume unexpected task messages to avoid warnings
    Process.demonitor(ref, [:flush])
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    # Task process died - find and clean up the request
    case find_key(state.requests, :task_ref, ref) do
      nil ->
        {:noreply, state}

      key ->
        # A task that exited normally already sent :coalescer_result before
        # exiting, and that message's handler replies to waiters, so only
        # crashes are handled here.
        if reason == :normal do
          Process.demonitor(ref, [:flush])
          {:noreply, state}
        else
          # Abnormal exit (crash) - reply with error to all waiters
          waiters = get_in(state, [:requests, key, :waiters]) || []
          Process.demonitor(ref, [:flush])

          Logger.warning("Fetch task crashed",
            key: LogFormat.reason(key),
            reason: LogFormat.reason(reason)
          )

          Enum.each(waiters, fn waiter -> GenServer.reply(waiter, {:error, :task_died}) end)
          {:noreply, %{state | requests: Map.delete(state.requests, key)}}
        end
    end
  end

  @impl GenServer
  def handle_info({:coalescer_result, pid, result}, state) do
    # Found by its task, not by the key it was asked for: a detached request
    # is no longer under that key, and another may be.
    key = find_key(state.requests, :task_pid, pid)

    case Map.pop(state.requests, key) do
      {nil, _value} ->
        {:noreply, state}

      {%{waiters: waiters, task_ref: ref, start_time: start_time}, requests} ->
        Process.demonitor(ref, [:flush])

        Enum.each(waiters, fn waiter ->
          GenServer.reply(waiter, result)
        end)

        elapsed = System.monotonic_time(:millisecond) - start_time

        Logger.debug("Request completed",
          key: LogFormat.reason(key),
          duration_ms: elapsed,
          clients_served: length(waiters)
        )

        {:noreply, %{state | requests: requests}}
    end
  end

  @impl GenServer
  def handle_info(msg, state) do
    Logger.warning("RequestCoalescer received unexpected message", message: LogFormat.reason(msg))
    {:noreply, state}
  end

  defp find_key(requests, field, value) do
    Enum.find_value(requests, fn {key, request} ->
      if Map.fetch!(request, field) == value, do: key
    end)
  end

  defp start_fetch(key, fetch_fn) do
    parent = self()

    {:ok, pid} =
      Tasks.start_child(Tymeslot.TaskSupervisor, fn ->
        result =
          try do
            fetch_fn.()
          rescue
            e ->
              # Recorded by module alone: the fetch runs with decrypted
              # credentials in scope, which an exception message can carry.
              ErrorTracking.report_error(
                {:raised, e.__struct__},
                __STACKTRACE__,
                key_context(key)
              )

              # The message is kept, once, in this server's own log, where
              # `LogFormat.reason/1` redacts it like every other logged reason.
              Logger.error("Calendar fetch raised",
                key: LogFormat.reason(key),
                exception: LogFormat.reason(e.__struct__),
                reason: LogFormat.reason(Exception.message(e))
              )

              # The waiters get the module only, never the message or the stack
              # trace, either of which can carry what the fetch had in scope.
              {:error, {:task_failed, e.__struct__}}
          catch
            :exit, {:timeout, _details} ->
              {:error, :timeout}

            :exit, reason ->
              kind = exit_kind(reason)

              Logger.warning("Calendar fetch exited",
                key: LogFormat.reason(key),
                kind: LogFormat.reason(kind),
                reason: LogFormat.reason(reason)
              )

              {:error, {:task_failed, kind}}
          end

        send(parent, {:coalescer_result, self(), result})
      end)

    ref = Process.monitor(pid)
    %{pid: pid, ref: ref}
  end

  defp key_context({user_id, _start_date, _end_date}) when is_integer(user_id),
    do: %{user_id: user_id}

  defp key_context(_key), do: %{}

  # An exit reason can carry an exception, with its message and stack trace,
  # or the arguments of the call that exited; only its kind is passed on.
  defp exit_kind({%{__exception__: true, __struct__: module}, _stacktrace}), do: module
  defp exit_kind(reason) when is_atom(reason), do: reason
  defp exit_kind({reason, _details}) when is_atom(reason), do: reason
  defp exit_kind(_reason), do: :exit
end
