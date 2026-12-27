defmodule Tymeslot.Integrations.Calendar.RequestCoalescerTest do
  use ExUnit.Case, async: true
  @moduletag :integrations

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar.Runtime.RequestCoalescer
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestHelpers.Eventually

  @receive_timeout 2_000
  @await_timeout 5_000

  setup do
    Agent.start_link(fn -> 0 end, name: __MODULE__.Counter)

    on_exit(fn ->
      if Process.whereis(__MODULE__.Counter) do
        try do
          Agent.stop(__MODULE__.Counter)
        catch
          :exit, _exit_signal -> :ok
        end
      end
    end)

    :ok
  end

  defp counter, do: Agent.get(__MODULE__.Counter, & &1)

  # Counts the waiters under this test's own key only: the coalescer's state is
  # shared by every concurrent test, so a total across keys could be satisfied
  # by another test's fetch.
  defp wait_for_waiters(key, expected_count) do
    Eventually.eventually(
      fn ->
        %{requests: requests} = :sys.get_state(RequestCoalescer)
        length(get_in(requests, [key, :waiters]) || []) >= expected_count
      end,
      timeout: @await_timeout,
      interval: 10,
      message: "Timed out waiting for #{expected_count} waiters"
    )
  end

  test "coalesces identical concurrent requests and shares the result" do
    parent = self()
    ref = make_ref()

    user_id = System.unique_integer([:positive])
    start_date = ~D[2024-01-01]
    end_date = ~D[2024-01-07]

    fetch_fn = fn ->
      Agent.update(__MODULE__.Counter, &(&1 + 1))
      send(parent, {:fetch_started, ref, self()})

      receive do
        {:release_fetch, ^ref} -> {:ok, [:event]}
      after
        @receive_timeout -> {:error, :test_timeout}
      end
    end

    tasks =
      for _task_num <- 1..5 do
        Task.async(fn ->
          send(parent, {:caller_ready, ref, self()})

          receive do
            {:go, ^ref} -> :ok
          end

          RequestCoalescer.coalesce(user_id, start_date, end_date, fn ->
            fetch_fn.()
          end)
        end)
      end

    for _i <- 1..5 do
      assert_receive {:caller_ready, ^ref, _pid}, @receive_timeout
    end

    Enum.each(tasks, fn task -> send(task.pid, {:go, ref}) end)

    assert_receive {:fetch_started, ^ref, fetch_pid}, @receive_timeout
    wait_for_waiters({user_id, start_date, end_date}, 5)
    send(fetch_pid, {:release_fetch, ref})

    results = Task.await_many(tasks, @await_timeout)

    assert Enum.all?(results, &(&1 == {:ok, [:event]}))
    assert counter() == 1
  end

  test "returns the same error to all waiters when the fetch fails" do
    parent = self()
    ref = make_ref()

    user_id = System.unique_integer([:positive])
    start_date = ~D[2024-02-01]
    end_date = ~D[2024-02-10]

    fetch_fn = fn ->
      Agent.update(__MODULE__.Counter, &(&1 + 1))
      send(parent, {:fetch_started, ref, self()})

      receive do
        {:release_fetch, ^ref} -> {:error, :timeout}
      after
        @receive_timeout -> {:error, :test_timeout}
      end
    end

    tasks =
      for _task_num <- 1..3 do
        Task.async(fn ->
          send(parent, {:caller_ready, ref, self()})

          receive do
            {:go, ^ref} -> :ok
          end

          RequestCoalescer.coalesce(user_id, start_date, end_date, fn ->
            fetch_fn.()
          end)
        end)
      end

    for _i <- 1..3 do
      assert_receive {:caller_ready, ^ref, _pid}, @receive_timeout
    end

    Enum.each(tasks, fn task -> send(task.pid, {:go, ref}) end)

    assert_receive {:fetch_started, ^ref, fetch_pid}, @receive_timeout
    wait_for_waiters({user_id, start_date, end_date}, 3)
    send(fetch_pid, {:release_fetch, ref})

    results = Task.await_many(tasks, @await_timeout)

    assert Enum.all?(results, &(&1 == {:error, :timeout}))
    assert counter() == 1
  end

  test "different keys run independently and each compute separately" do
    n = 3

    tasks =
      for i <- 1..n do
        user_id = System.unique_integer([:positive])

        Task.async(fn ->
          RequestCoalescer.coalesce(user_id, ~D[2024-03-01], ~D[2024-03-07], fn ->
            Agent.update(__MODULE__.Counter, &(&1 + 1))
            {:ok, {:result, i}}
          end)
        end)
      end

    results = Task.await_many(tasks, @await_timeout)

    # Each key should have triggered its own fetch
    assert counter() == n
    assert Enum.all?(results, &match?({:ok, {:result, _}}, &1))
  end

  describe "detach_user/1 while a fetch is held open" do
    # A caller whose fetch reports itself and then answers what it is sent.
    defp held_request(user_id) do
      test_pid = self()

      Task.async(fn ->
        RequestCoalescer.coalesce(user_id, ~D[2024-05-01], ~D[2024-05-07], fn ->
          send(test_pid, {:fetching, user_id, self()})

          receive do
            {:answer, result} -> result
          after
            @receive_timeout -> {:error, :test_timeout}
          end
        end)
      end)
    end

    defp key(user_id), do: {user_id, ~D[2024-05-01], ~D[2024-05-07]}

    test "the next caller fetches afresh and those already waiting get the first answer" do
      user_id = System.unique_integer([:positive])

      first = held_request(user_id)
      assert_receive {:fetching, ^user_id, old_fetch}, @receive_timeout
      joined = held_request(user_id)
      wait_for_waiters(key(user_id), 2)

      assert RequestCoalescer.detach_user(user_id) == :ok

      late = held_request(user_id)
      assert_receive {:fetching, ^user_id, new_fetch}, @receive_timeout

      # The older read answers first, so its result must not reach the late
      # caller waiting under the same key.
      send(old_fetch, {:answer, {:ok, [:old]}})
      assert Task.await_many([first, joined], @await_timeout) == [{:ok, [:old]}, {:ok, [:old]}]

      send(new_fetch, {:answer, {:ok, [:new]}})
      assert Task.await(late, @await_timeout) == {:ok, [:new]}
    end

    test "a detached fetch that is killed still answers its callers" do
      user_id = System.unique_integer([:positive])

      waiting = held_request(user_id)
      assert_receive {:fetching, ^user_id, fetch}, @receive_timeout

      RequestCoalescer.detach_user(user_id)
      Process.exit(fetch, :kill)

      assert Task.await(waiting, @await_timeout) == {:error, :task_died}
    end

    test "leaves another user's fetch to be joined" do
      user_id = System.unique_integer([:positive])
      other_id = System.unique_integer([:positive])

      first = held_request(other_id)
      assert_receive {:fetching, ^other_id, fetch}, @receive_timeout

      RequestCoalescer.detach_user(user_id)

      joined = held_request(other_id)
      wait_for_waiters(key(other_id), 2)
      send(fetch, {:answer, {:ok, [:shared]}})

      assert Task.await_many([first, joined], @await_timeout) ==
               [{:ok, [:shared]}, {:ok, [:shared]}]
    end
  end

  test "runs the fetch with the caller's correlation id and error context" do
    ErrorTracking.put_context(correlation_id: "abc12345", user_id: 7)
    user_id = System.unique_integer([:positive])

    fetch_fn = fn ->
      {:ok,
       [
         %{
           correlation_id: Logger.metadata()[:correlation_id],
           tracker: ErrorTracker.get_context()["correlation_id"]
         }
       ]}
    end

    assert {:ok, [seen]} =
             RequestCoalescer.coalesce(user_id, ~D[2024-02-01], ~D[2024-02-07], fetch_fn)

    assert seen == %{correlation_id: "abc12345", tracker: "abc12345"}
  end

  describe "a fetch that fails" do
    # Stands in for a credential the fetch had in scope.
    @secret "password=hunter2"

    defp refute_leaks(reason) do
      rendered = inspect(reason, limit: :infinity, printable_limit: :infinity)

      refute rendered =~ "hunter2"
      refute rendered =~ ".ex:"
      refute rendered =~ "stacktrace"
    end

    test "tells a waiter on a raising call the exception's kind and nothing else" do
      assert {:error, {:task_failed, RuntimeError} = reason} =
               RequestCoalescer.coalesce(9_101, ~D[2024-04-01], ~D[2024-04-07], fn ->
                 raise @secret
               end)

      refute_leaks(reason)
    end

    test "tells a waiter on an exiting call the exit's kind and nothing else" do
      assert {:error, {:task_failed, :shutdown} = reason} =
               RequestCoalescer.coalesce(9_102, ~D[2024-04-01], ~D[2024-04-07], fn ->
                 exit({:shutdown, @secret})
               end)

      refute_leaks(reason)
    end

    test "tells a waiter on a call that exited with an exception only its kind" do
      assert {:error, {:task_failed, ArgumentError} = reason} =
               RequestCoalescer.coalesce(9_103, ~D[2024-04-01], ~D[2024-04-07], fn ->
                 exit({%ArgumentError{message: @secret}, [{__MODULE__, :fetch, 0, []}]})
               end)

      refute_leaks(reason)
    end

    # The fetch task restores the caller's `$callers` before the fetch runs and
    # keeps them when it logs the failure, so the log is the test's own.
    test "keeps a raised exception's message in the server log" do
      LogCapture.attach(scope: :test)

      {:error, {:task_failed, RuntimeError}} =
        RequestCoalescer.coalesce(9_104, ~D[2024-04-01], ~D[2024-04-07], fn ->
          raise "the server closed the connection"
        end)

      event = LogCapture.await_log("Calendar fetch raised")
      assert event.meta.exception == "RuntimeError"
      assert event.meta.reason =~ "the server closed the connection"
    end

    test "keeps an exit's reason in the server log" do
      LogCapture.attach(scope: :test)

      {:error, {:task_failed, :shutdown}} =
        RequestCoalescer.coalesce(9_105, ~D[2024-04-01], ~D[2024-04-07], fn ->
          exit({:shutdown, :server_gone})
        end)

      event = LogCapture.await_log("Calendar fetch exited")
      assert event.meta.kind == ":shutdown"
      assert event.meta.reason =~ "server_gone"
    end
  end
end
