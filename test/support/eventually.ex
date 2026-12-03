defmodule Tymeslot.TestHelpers.Eventually do
  @moduledoc """
  Polls a condition until it holds, for a test waiting on work another process
  does: a LiveView handling a message, a supervised task writing a row, a
  GenServer reaching a state. It replaces `Process.sleep/1`, which is either
  too short on a loaded machine or wastes time on an idle one.

      trigger_update()
      eventually(fn -> assert render(view) =~ "Successfully saved" end)

  The budget is a ceiling, not a wait: a condition that already holds returns
  on the first attempt, so a generous default costs a passing test nothing.
  It is generous because the suite runs partitioned, one scheduler to a
  partition, on a CPU quota the gate can oversubscribe. There a single
  `render/1` or database read can take hundreds of milliseconds, and the
  whole node can be descheduled for 100 ms at a time.

  An attempt fails by returning `nil` or `false`, raising any exception, or
  exiting (`:sys.get_state/1` on a process that is restarting). A condition
  that is not there yet often fails with a `MatchError`, `KeyError` or
  `Ecto.NoResultsError` rather than an assertion, so all of these are
  retried. However long an attempt takes, at least three are made before
  giving up, so one slow attempt cannot use up the budget on its own.

  ## Options

    * `:timeout` - how long to keep trying, in milliseconds (default 5000)
    * `:interval` - pause between attempts, in milliseconds (default 50)
    * `:message` - explains what was being waited for; the failure message
      gives it ahead of the last attempt's own failure
  """

  @default_timeout 5_000
  @default_interval 50
  @min_attempts 3

  @doc """
  Calls `func` until it returns a truthy value, and returns that value.

  Raises `ExUnit.AssertionError` once `:timeout` has passed and at least
  #{@min_attempts} attempts have failed, reporting the last failure.
  """
  @spec eventually((-> any()), keyword()) :: any()
  def eventually(func, opts \\ []) when is_function(func, 0) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    started = now()

    poll(func, %{
      deadline: started + timeout,
      started: started,
      interval: Keyword.get(opts, :interval, @default_interval),
      message: Keyword.get(opts, :message),
      attempts: 1
    })
  end

  defp poll(func, state) do
    case attempt(func) do
      {:ok, result} ->
        result

      {:retry, failure} ->
        if state.attempts < @min_attempts or now() < state.deadline do
          Process.sleep(state.interval)
          poll(func, %{state | attempts: state.attempts + 1})
        else
          fail(failure, state)
        end
    end
  end

  defp attempt(func) do
    case func.() do
      falsy when falsy in [nil, false] -> {:retry, :falsy}
      result -> {:ok, result}
    end
  rescue
    exception -> {:retry, {:raised, exception, __STACKTRACE__}}
  catch
    :exit, reason -> {:retry, {:exited, reason, __STACKTRACE__}}
  end

  defp fail(failure, state) do
    message = failure_message(failure, state)

    case failure do
      {_kind, _reason, stacktrace} ->
        reraise ExUnit.AssertionError, [message: message], stacktrace

      :falsy ->
        raise ExUnit.AssertionError, message: message
    end
  end

  defp failure_message(failure, state) do
    header =
      "eventually/2 gave up after #{now() - state.started}ms and #{state.attempts} attempts"

    last = "Last failure:\n#{describe(failure)}"

    case state.message do
      nil -> "#{header}\n\n#{last}"
      custom -> "#{header}\n\n#{custom}\n\n#{last}"
    end
  end

  defp describe(:falsy), do: "the condition returned nil or false"
  defp describe({:raised, exception, _stacktrace}), do: Exception.format_banner(:error, exception)
  defp describe({:exited, reason, _stacktrace}), do: Exception.format_banner(:exit, reason)

  defp now, do: System.monotonic_time(:millisecond)
end
