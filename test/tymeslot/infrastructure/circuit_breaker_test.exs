defmodule Tymeslot.Infrastructure.CircuitBreakerTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  import ExUnit.CaptureLog

  alias Tymeslot.Infrastructure.CircuitBreaker

  @registry Tymeslot.Infrastructure.CircuitBreakerRegistry

  defp via_name(key \\ nil) do
    key = key || "cb_test_#{System.unique_integer([:positive])}"
    {:via, Registry, {@registry, key}}
  end

  defp start_breaker(opts \\ []) do
    name = Keyword.get(opts, :name, via_name())
    config = Keyword.get(opts, :config, %{})

    start_supervised!({CircuitBreaker, name: name, config: config})

    name
  end

  # The breaker measures time with System.monotonic_time/1, so rather than
  # sleeping past a window the tests move its recorded timestamps into the past.
  defp long_ago, do: System.monotonic_time(:millisecond) - 120_000

  defp expire_time_window(name),
    do: :sys.replace_state(name, &%{&1 | window_start: long_ago()})

  defp expire_recovery_timeout(name),
    do: :sys.replace_state(name, &%{&1 | last_failure_time: long_ago()})

  describe "closed state" do
    test "successful calls return {:ok, result}" do
      name = start_breaker()

      assert {:ok, 42} = CircuitBreaker.call(name, fn -> {:ok, 42} end)
    end

    test "successful calls increment success_count" do
      name = start_breaker()

      CircuitBreaker.call(name, fn -> {:ok, :a} end)
      CircuitBreaker.call(name, fn -> {:ok, :b} end)

      assert %{success_count: 2, failure_count: 0, status: :closed} =
               CircuitBreaker.status(name)
    end

    test "failed calls increment failure_count" do
      name = start_breaker(config: %{failure_threshold: 10})

      CircuitBreaker.call(name, fn -> {:provider_error, :boom} end)
      CircuitBreaker.call(name, fn -> {:provider_error, :boom} end)

      assert %{failure_count: 2, status: :closed} = CircuitBreaker.status(name)
    end

    test "a local, non-provider error leaves the breaker closed and untouched" do
      name = start_breaker(config: %{failure_threshold: 1})

      assert {:error, :insufficient_scope} =
               CircuitBreaker.call(name, fn -> {:error, :insufficient_scope} end)

      assert %{status: :closed, failure_count: 0} = CircuitBreaker.status(name)
    end

    test "non-tagged-tuple returns are wrapped in {:ok, result}" do
      name = start_breaker()

      assert {:ok, :raw_value} = CircuitBreaker.call(name, fn -> :raw_value end)
      assert {:ok, "string"} = CircuitBreaker.call(name, fn -> "string" end)
    end

    test "bare :ok is passed through unchanged" do
      name = start_breaker()

      assert :ok = CircuitBreaker.call(name, fn -> :ok end)

      assert %{success_count: 1, failure_count: 0, status: :closed} =
               CircuitBreaker.status(name)
    end

    test "exceptions are caught and ignored, not counted as provider failures" do
      name = start_breaker(config: %{failure_threshold: 10})

      assert {:error, %RuntimeError{}} =
               CircuitBreaker.call(name, fn -> raise "boom" end)

      assert %{failure_count: 0} = CircuitBreaker.status(name)
    end

    test "a 3-element {:error, reason, message} return counts as a failure, not a success" do
      name = start_breaker(config: %{failure_threshold: 1})

      assert {:error, :network_error, "boom"} =
               CircuitBreaker.call(name, fn -> {:error, :network_error, "boom"} end)

      assert %{status: :open} = CircuitBreaker.status(name)
    end

    test "an unrecognised outcome from a custom :classify function is treated as :ignore rather than crashing the breaker" do
      name = start_breaker()

      log =
        capture_log(fn ->
          assert {:ok, :whatever} =
                   CircuitBreaker.call(name, fn -> {:ok, :whatever} end,
                     classify: fn _result -> :bogus end
                   )
        end)

      assert log =~ "unrecognised outcome"

      # The breaker survived and treated the bogus outcome as :ignore (untouched state).
      assert %{status: :closed, success_count: 0, failure_count: 0} = CircuitBreaker.status(name)
    end
  end

  describe "state change telemetry" do
    # The breaker emits from its own process, which the test's scope does not
    # cover, so the handler picks the breaker's events out by its name.
    defp capture_state_changes(name) do
      id = {:state_change_capture, make_ref()}
      parent = self()

      :telemetry.attach(
        id,
        [:tymeslot, :circuit_breaker, :state_change],
        fn _event, _measurements, metadata, _config ->
          if metadata.breaker == name, do: send(parent, {:state_change, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "carries the labels the breaker was started with" do
      name = via_name()
      capture_state_changes(name)

      start_supervised!(
        {CircuitBreaker,
         name: name, config: %{failure_threshold: 1}, labels: [kind: :calendar, provider: :caldav]}
      )

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      assert_receive {:state_change,
                      %{kind: :calendar, provider: :caldav, old_state: :closed, new_state: :open}}
    end

    test "a breaker started without labels reports itself as other" do
      name = via_name()
      capture_state_changes(name)
      start_breaker(name: name, config: %{failure_threshold: 1})

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      assert_receive {:state_change,
                      %{kind: :other, provider: :other, old_state: :closed, new_state: :open}}
    end
  end

  describe "closed -> open transition" do
    test "opens after failure_threshold failures within time window" do
      name = start_breaker(config: %{failure_threshold: 3, time_window: 60_000})

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      assert %{status: :closed} = CircuitBreaker.status(name)

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      assert %{status: :open} = CircuitBreaker.status(name)
    end

    test "failures outside time window don't count toward threshold" do
      name =
        start_breaker(config: %{failure_threshold: 3, time_window: 60_000})

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      expire_time_window(name)

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      # Should still be closed because window reset cleared earlier failures
      assert %{status: :closed} = CircuitBreaker.status(name)
    end
  end

  describe "success_clears_failures" do
    test "only failures in a row open the breaker" do
      name = start_breaker(config: %{failure_threshold: 2, success_clears_failures: true})

      for _round <- 1..3 do
        CircuitBreaker.call(name, fn -> {:provider_error, :slow} end)
        CircuitBreaker.call(name, fn -> {:ok, :good} end)
      end

      assert %{status: :closed, failure_count: 0} = CircuitBreaker.status(name)

      CircuitBreaker.call(name, fn -> {:provider_error, :slow} end)
      CircuitBreaker.call(name, fn -> {:provider_error, :slow} end)

      assert %{status: :open} = CircuitBreaker.status(name)
    end

    test "a success leaves the count alone without it" do
      name = start_breaker(config: %{failure_threshold: 2})

      CircuitBreaker.call(name, fn -> {:provider_error, :slow} end)
      CircuitBreaker.call(name, fn -> {:ok, :good} end)

      assert %{status: :closed, failure_count: 1} = CircuitBreaker.status(name)
    end
  end

  describe "open state" do
    test "calls immediately return {:error, :circuit_open}" do
      name = start_breaker(config: %{failure_threshold: 1, recovery_timeout: 60_000})

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      assert %{status: :open} = CircuitBreaker.status(name)
      assert {:error, :circuit_open} = CircuitBreaker.call(name, fn -> {:ok, :ignored} end)
    end
  end

  describe "refusing?/1" do
    test "is true only while a call would be refused, and changes nothing" do
      name = start_breaker(config: %{failure_threshold: 1, recovery_timeout: 60_000})
      refute CircuitBreaker.refusing?(name)

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      assert CircuitBreaker.refusing?(name)
      assert %{status: :open} = CircuitBreaker.status(name)
    end

    test "is false once the recovery timeout has elapsed, though the breaker still reads open" do
      name = start_breaker(config: %{failure_threshold: 1, recovery_timeout: 0})

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)

      refute CircuitBreaker.refusing?(name)
      assert %{status: :open} = CircuitBreaker.status(name)
      assert {:ok, :trial} = CircuitBreaker.call(name, fn -> {:ok, :trial} end)
    end
  end

  describe "refusing?/1 while half-open" do
    setup do
      name =
        start_breaker(
          config: %{failure_threshold: 1, recovery_timeout: 60_000, half_open_requests: 1}
        )

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      expire_recovery_timeout(name)

      parent = self()

      probe =
        Task.async(fn ->
          CircuitBreaker.call(name, fn ->
            send(parent, :probing)

            receive do
              :finish -> {:ok, :done}
            end
          end)
        end)

      assert_receive :probing
      on_exit(fn -> send(probe.pid, :finish) end)
      %{name: name, probe: probe}
    end

    test "is true once every probe of the round is out, as a call would be refused", %{
      name: name
    } do
      assert %{status: :half_open} = CircuitBreaker.status(name)
      assert CircuitBreaker.refusing?(name)
      assert {:error, :circuit_open} = CircuitBreaker.call(name, fn -> {:ok, :refused} end)
    end

    test "is false once the round has stalled, as a call would start a new one", %{name: name} do
      :sys.replace_state(name, &%{&1 | half_open_started_at: long_ago()})

      refute CircuitBreaker.refusing?(name)
      assert {:ok, :probed} = CircuitBreaker.call(name, fn -> {:ok, :probed} end)
    end

    test "is false once the probe has come back", %{name: name, probe: probe} do
      send(probe.pid, :finish)
      assert {:ok, :done} = Task.await(probe)
      :sys.get_state(name)

      refute CircuitBreaker.refusing?(name)
    end
  end

  describe "open -> half-open transition" do
    test "transitions to half-open after recovery_timeout" do
      name =
        start_breaker(
          config: %{
            failure_threshold: 1,
            recovery_timeout: 60_000,
            half_open_requests: 1
          }
        )

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(name)

      expire_recovery_timeout(name)

      # Next call should go through (half-open)
      assert {:ok, :recovered} = CircuitBreaker.call(name, fn -> {:ok, :recovered} end)
      assert %{status: :closed} = CircuitBreaker.status(name)
    end
  end

  describe "half-open state" do
    test "success closes the circuit after half_open_requests successful calls" do
      name =
        start_breaker(
          config: %{
            failure_threshold: 1,
            recovery_timeout: 60_000,
            half_open_requests: 2
          }
        )

      # Open the breaker
      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(name)

      expire_recovery_timeout(name)

      # First half-open success
      assert {:ok, :ok1} = CircuitBreaker.call(name, fn -> {:ok, :ok1} end)

      # Second half-open success should close
      assert {:ok, :ok2} = CircuitBreaker.call(name, fn -> {:ok, :ok2} end)
      assert %{status: :closed} = CircuitBreaker.status(name)
    end

    test "an :ignore outcome releases the grant instead of permanently spending it" do
      name =
        start_breaker(
          config: %{
            failure_threshold: 1,
            recovery_timeout: 60_000,
            half_open_requests: 2
          }
        )

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(name)

      expire_recovery_timeout(name)

      # A local, non-provider error must not permanently burn one of the
      # round's two grants — otherwise only one success is ever reachable
      # and the circuit can never close.
      assert {:error, :insufficient_scope} =
               CircuitBreaker.call(name, fn -> {:error, :insufficient_scope} end)

      assert {:ok, :ok1} = CircuitBreaker.call(name, fn -> {:ok, :ok1} end)
      assert {:ok, :ok2} = CircuitBreaker.call(name, fn -> {:ok, :ok2} end)

      assert %{status: :closed} = CircuitBreaker.status(name)
    end

    test "failure in half-open immediately reopens the circuit" do
      name =
        start_breaker(
          config: %{
            failure_threshold: 1,
            recovery_timeout: 60_000,
            half_open_requests: 3
          }
        )

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(name)

      expire_recovery_timeout(name)

      # Fail in half-open
      assert {:provider_error, :fail_again} =
               CircuitBreaker.call(name, fn -> {:provider_error, :fail_again} end)

      assert %{status: :open} = CircuitBreaker.status(name)
    end
  end

  describe "reset/1" do
    test "resets circuit to closed state" do
      name = start_breaker(config: %{failure_threshold: 1, recovery_timeout: 60_000})

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(name)

      CircuitBreaker.reset(name)

      # status/1 is a call, so it linearizes after the preceding cast; no sleep needed
      assert %{status: :closed, failure_count: 0, success_count: 0} =
               CircuitBreaker.status(name)
    end
  end

  describe "status/1" do
    test "returns correct state map" do
      name = start_breaker()

      status = CircuitBreaker.status(name)

      assert %{status: :closed, failure_count: 0, success_count: 0, config: config} = status

      assert config == %{
               failure_threshold: 5,
               time_window: :timer.minutes(1),
               recovery_timeout: :timer.minutes(5),
               half_open_requests: 3,
               success_clears_failures: false
             }
    end
  end

  describe "custom config" do
    test "merges user config with defaults" do
      name = start_breaker(config: %{failure_threshold: 10})

      %{config: config} = CircuitBreaker.status(name)

      assert config.failure_threshold == 10
      # Defaults should still be present
      assert config.recovery_timeout == :timer.minutes(5)
      assert config.half_open_requests == 3
    end
  end

  describe "idle timeout" do
    test "defaults to :infinity so a statically supervised breaker is never idle-stopped" do
      name = start_breaker()

      assert %{idle_timeout: :infinity} = :sys.get_state(name)
    end

    test "an explicit :idle_timeout is armed and self-stops the breaker after that many ms" do
      name = via_name()
      start_supervised!({CircuitBreaker, name: name, config: %{}, idle_timeout: 50})
      pid = GenServer.whereis(name)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end
  end

  describe "state persistence across GenServer restart" do
    # The breaker GenServer crashing must not reset recovery progress: a
    # recovering external service must still see `:open` / `:half_open`, not a
    # fresh `:closed` budget that hammers it with retries.
    @describetag :persistence

    defp start_under_own_supervisor(breaker_name, config) do
      child = {CircuitBreaker, name: breaker_name, config: config}
      {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)
      on_exit(fn -> stop_supervisor(sup) end)
      sup
    end

    defp stop_supervisor(sup) do
      if Process.alive?(sup), do: Supervisor.stop(sup, :normal, 500)
    rescue
      _error -> :ok
    catch
      :exit, _reason -> :ok
    end

    defp kill_breaker_and_wait(breaker_name) do
      pid = GenServer.whereis(breaker_name)
      assert is_pid(pid)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}

      wait_for_new_pid(breaker_name, pid, 100)
    end

    defp wait_for_new_pid(_breaker_name, _old_pid, 0), do: nil

    defp wait_for_new_pid(breaker_name, old_pid, retries) do
      case GenServer.whereis(breaker_name) do
        new_pid when is_pid(new_pid) and new_pid != old_pid ->
          new_pid

        _not_yet ->
          tag = make_ref()
          Process.send_after(self(), tag, 10)

          receive do
            ^tag -> wait_for_new_pid(breaker_name, old_pid, retries - 1)
          end
      end
    end

    defp clear_persisted(name) do
      :ets.delete(:circuit_breaker_state_table, name)
    end

    defp backdate_past_recovery(breaker_name) do
      :sys.replace_state(breaker_name, fn state ->
        backdated = System.monotonic_time(:millisecond) - state.config.recovery_timeout - 10
        %{state | last_failure_time: backdated}
      end)
    end

    test "breaker tripped to :open stays :open after a crash and restart" do
      breaker_name = via_name("cb_restart_open_#{System.unique_integer([:positive])}")
      on_exit(fn -> clear_persisted(breaker_name) end)

      start_under_own_supervisor(breaker_name, %{
        failure_threshold: 1,
        recovery_timeout: 60_000
      })

      assert {:provider_error, :fail} =
               CircuitBreaker.call(breaker_name, fn -> {:provider_error, :fail} end)

      assert %{status: :open} = CircuitBreaker.status(breaker_name)

      restarted_pid = kill_breaker_and_wait(breaker_name)
      assert is_pid(restarted_pid)

      # External service must not be hit on the very first call after restart.
      assert %{status: :open} = CircuitBreaker.status(breaker_name)

      assert {:error, :circuit_open} =
               CircuitBreaker.call(breaker_name, fn -> {:ok, :touched} end)
    end

    test "half-open breaker comes back as :half_open after a crash" do
      breaker_name = via_name("cb_restart_half_#{System.unique_integer([:positive])}")
      on_exit(fn -> clear_persisted(breaker_name) end)

      start_under_own_supervisor(breaker_name, %{
        failure_threshold: 1,
        recovery_timeout: 60_000,
        half_open_requests: 3
      })

      # Trip to open.
      CircuitBreaker.call(breaker_name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(breaker_name)

      # Backdate last_failure_time past the recovery timeout so the next call
      # transitions to :half_open without waiting real time.
      backdate_past_recovery(breaker_name)
      assert {:ok, :recovering} = CircuitBreaker.call(breaker_name, fn -> {:ok, :recovering} end)
      assert %{status: :half_open} = CircuitBreaker.status(breaker_name)

      restarted_pid = kill_breaker_and_wait(breaker_name)
      assert is_pid(restarted_pid)

      # Must remain :half_open — not snap back to :closed with a zero-failure budget.
      assert %{status: :half_open, failure_count: failure_count} =
               CircuitBreaker.status(breaker_name)

      # Failure count from the previous run is preserved.
      assert failure_count >= 1
    end

    test "reset/1 persists :closed so a crash-restart comes back :closed, not :open" do
      breaker_name = via_name("cb_restart_reset_#{System.unique_integer([:positive])}")
      on_exit(fn -> clear_persisted(breaker_name) end)

      start_under_own_supervisor(breaker_name, %{
        failure_threshold: 1,
        recovery_timeout: 60_000
      })

      # Trip to :open.
      CircuitBreaker.call(breaker_name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(breaker_name)

      # Reset to :closed — this must also update the ETS snapshot.
      CircuitBreaker.reset(breaker_name)

      # status/1 is a call, so it linearizes after the preceding cast; no sleep needed.
      assert %{status: :closed} = CircuitBreaker.status(breaker_name)

      restarted_pid = kill_breaker_and_wait(breaker_name)
      assert is_pid(restarted_pid)

      # The persisted snapshot must reflect the reset, not the earlier :open state.
      assert %{status: :closed, failure_count: 0} = CircuitBreaker.status(breaker_name)
    end
  end

  # The reason the breaker grants permission rather than executing the work:
  # a breaker that runs the function inside its own GenServer caps concurrency
  # on the dependency it protects at one caller.
  describe "concurrency" do
    test "callers run concurrently instead of queueing behind the breaker" do
      name = start_breaker(config: %{failure_threshold: 10})
      parent = self()
      concurrency = 5

      tasks =
        for i <- 1..concurrency do
          Task.async(fn ->
            CircuitBreaker.call(name, fn ->
              send(parent, {:inside, i, self()})

              # Every caller holds here until all of them have arrived. Under a
              # breaker that executed the work itself, the second caller would
              # still be waiting in the mailbox and this would never resolve.
              receive do
                :release -> {:ok, i}
              after
                2_000 -> {:error, :never_released}
              end
            end)
          end)
        end

      arrivals =
        for _arrival <- 1..concurrency do
          assert_receive {:inside, i, pid}
          {i, pid}
        end

      assert arrivals |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.to_list(1..concurrency)

      Enum.each(arrivals, fn {_i, pid} -> send(pid, :release) end)

      results = Task.await_many(tasks, 5_000)

      assert Enum.sort(results) == Enum.map(1..concurrency, &{:ok, &1})
    end

    test "an open circuit still refuses without running the function" do
      name = start_breaker(config: %{failure_threshold: 1, recovery_timeout: 60_000})
      parent = self()

      CircuitBreaker.call(name, fn -> {:provider_error, :fail} end)
      assert %{status: :open} = CircuitBreaker.status(name)

      assert {:error, :circuit_open} =
               CircuitBreaker.call(name, fn ->
                 send(parent, :should_not_run)
                 {:ok, :ran}
               end)

      refute_received :should_not_run
    end
  end
end
