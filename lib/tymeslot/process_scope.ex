defmodule Tymeslot.ProcessScope do
  @moduledoc """
  Scopes node-wide state to the test a process works for, so that tests
  touching that state can run concurrently.

  Application env (`Tymeslot.AppEnv`), the rate limiter's table
  (`Tymeslot.Security.RateLimit`) and the frozen clock (`Tymeslot.Clock`) are
  shared by every process on the node. With `:process_scoped_test_state` set
  (`config/test.exs` only), each of them is scoped to a test:

    * `current/0` names the scope a process belongs to: the oldest process in
      its `$callers`, or the process itself when it has none. A test process,
      the LiveViews it mounts and the tasks those start therefore share one
      scope, the test's own pid.
    * `find/2` looks a value up in the dictionary of the calling process, then
      of each process in its `$callers`, nearest first, so a value a test
      stores is seen by the processes working for it.

  The flag is read at compile time. Without it, `current/0` is the constant
  `:node` and `find/2` reads only the calling process's dictionary.

  A process not started from the test (an application GenServer, or a job a
  live Oban queue picks up) has no `$callers` leading back to it, so it belongs
  to its own scope and never sees the test's. A test relying on such a process
  to see its state has to run `async: false` and use the node-wide state.
  """

  @scoped Application.compile_env(:tymeslot, :process_scoped_test_state, false)

  @typedoc "`:node` outside the test suite, otherwise the pid of the owning test."
  @type scope :: :node | pid()

  if @scoped do
    @doc "The scope the calling process belongs to."
    @spec current() :: scope()
    def current do
      case Process.get(:"$callers") do
        [_first | _rest] = callers -> List.last(callers)
        _none -> self()
      end
    end

    @doc """
    The first `{:ok, value}` that `fun` returns for the value stored under
    `dict_key`, searching the calling process and then its `$callers`, or
    `:error` when none of them yields one.
    """
    @spec find(term(), (term() -> {:ok, term()} | :error)) :: {:ok, term()} | :error
    def find(dict_key, fun) do
      with :error <- from_value(Process.get(dict_key, :none), fun) do
        find_in_callers(Process.get(:"$callers", []), dict_key, fun)
      end
    end

    defp find_in_callers([], _dict_key, _fun), do: :error

    defp find_in_callers([caller | callers], dict_key, fun) do
      stored =
        case :erlang.process_info(caller, {:dictionary, dict_key}) do
          {{:dictionary, ^dict_key}, :undefined} -> :none
          {{:dictionary, ^dict_key}, value} -> value
          :undefined -> :none
        end

      with :error <- from_value(stored, fun) do
        find_in_callers(callers, dict_key, fun)
      end
    end
  else
    @doc "The scope the calling process belongs to."
    @spec current() :: scope()
    def current, do: :node

    @doc """
    The `{:ok, value}` that `fun` returns for the value stored under
    `dict_key` in the calling process, or `:error`.
    """
    @spec find(term(), (term() -> {:ok, term()} | :error)) :: {:ok, term()} | :error
    def find(dict_key, fun), do: from_value(Process.get(dict_key, :none), fun)
  end

  defp from_value(:none, _fun), do: :error
  defp from_value(value, fun), do: fun.(value)
end
