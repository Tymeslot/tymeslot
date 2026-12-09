defmodule Tymeslot.ProcessScopeTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Tymeslot.ProcessScope

  @key :"$process_scope_test"

  # Runs `fun` in a process with no `$callers`, as an application process
  # would, and returns its result.
  defp outside_the_test(fun) do
    parent = self()
    spawn(fn -> send(parent, {:outside, fun.()}) end)
    assert_receive {:outside, result}
    result
  end

  defp found(value), do: {:ok, value}

  describe "current/0" do
    test "is the test process in the test itself" do
      assert ProcessScope.current() == self()
    end

    test "is the test process in a task the test starts, however deep" do
      test_pid = self()

      assert Task.await(Task.async(&ProcessScope.current/0)) == test_pid

      assert Task.await(Task.async(fn -> Task.await(Task.async(&ProcessScope.current/0)) end)) ==
               test_pid
    end

    test "is the process itself when nothing started it from a test" do
      pid = outside_the_test(fn -> {self(), ProcessScope.current()} end)
      assert {same, same} = pid
      refute same == self()
    end
  end

  describe "find/2" do
    test "reads the calling process's own value first" do
      Process.put(@key, :test)

      assert Task.await(
               Task.async(fn ->
                 Process.put(@key, :task)
                 ProcessScope.find(@key, &found/1)
               end)
             ) == {:ok, :task}
    end

    test "falls back along $callers, nearest first" do
      Process.put(@key, :test)

      assert Task.await(Task.async(fn -> ProcessScope.find(@key, &found/1) end)) == {:ok, :test}

      assert Task.await(
               Task.async(fn ->
                 Process.put(@key, :middle)
                 Task.await(Task.async(fn -> ProcessScope.find(@key, &found/1) end))
               end)
             ) == {:ok, :middle}
    end

    test "skips a value the function rejects and keeps looking" do
      Process.put(@key, :wanted)

      result =
        Task.await(
          Task.async(fn ->
            Process.put(@key, :rejected)

            ProcessScope.find(@key, fn value ->
              if value == :wanted, do: {:ok, value}, else: :error
            end)
          end)
        )

      assert result == {:ok, :wanted}
    end

    test "is :error when no process in the chain holds a value" do
      assert ProcessScope.find(@key, &found/1) == :error
      assert Task.await(Task.async(fn -> ProcessScope.find(@key, &found/1) end)) == :error
    end

    test "never reaches a test's value from outside its process tree" do
      Process.put(@key, :test)
      assert outside_the_test(fn -> ProcessScope.find(@key, &found/1) end) == :error
    end
  end
end
