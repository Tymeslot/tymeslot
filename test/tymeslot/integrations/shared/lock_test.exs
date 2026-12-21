defmodule Tymeslot.Integrations.Shared.LockTest do
  @moduledoc """
  Tests for integration lock mechanism to prevent concurrent operations.

  A holder keeps its lock by blocking inside `with_lock/2` until the test
  releases it with a message, so a contender always meets a held lock however
  slowly the machine schedules either process. A holder that must stay alive
  for the whole test sleeps forever instead.
  """

  # async: false because we are deleting a global ETS table
  use ExUnit.Case, async: false
  @moduletag :integrations
  @moduletag sync: :global_state

  import Tymeslot.TestHelpers.Eventually
  alias Tymeslot.Integrations.Shared.Lock

  @table :integration_operation_locks

  describe "with_slot/3" do
    test "gives up as :busy while another caller holds the key" do
      key = "slot_held_elsewhere"
      parent = self()

      pid =
        spawn(fn ->
          Lock.with_slot(key, 1_000, fn ->
            send(parent, :holding)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :holding
      assert {:error, :busy} = Lock.with_slot(key, 0, fn -> :ran end)

      Process.exit(pid, :kill)
      assert Lock.with_slot(key, 5_000, fn -> :ran end) == :ran
    end
  end

  describe "with_lock/2" do
    test "ensures table exists when manager is running" do
      # Ensure it's started
      if !Process.whereis(Lock), do: Lock.start_link([])

      assert :ets.info(@table) != :undefined

      # Calling with_lock should succeed
      result = Lock.with_lock("test_key", fn -> :ok end)
      assert result == :ok
    end

    test "serializes execution" do
      test_pid = self()

      # Start a process that holds the lock
      holder =
        spawn_link(fn ->
          Lock.with_lock("lock_456", fn ->
            send(test_pid, :locked)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :locked

      # Try to get the same lock
      assert {:error, :refresh_in_progress} =
               Lock.with_lock("lock_456", fn -> :ok end)

      send(holder, :release)
    end

    test "recovers from GenServer crash" do
      # Acquire a lock
      assert :ok = Lock.with_lock("temp_lock", fn -> :ok end)

      # Verify table exists
      assert :ets.info(@table) != :undefined

      # Kill the GenServer
      pid = Process.whereis(Lock)
      Process.exit(pid, :kill)

      # Wait for restart
      eventually(fn ->
        # Ensure the process is registered again and is a NEW pid
        new_pid = Process.whereis(Lock)
        assert is_pid(new_pid), "Lock GenServer was not restarted"
        assert new_pid != pid
        # New GenServer should have recreated the table
        assert :ets.info(@table) != :undefined
      end)

      # Should be able to acquire the "same" lock again because the old table is gone
      assert :ok = Lock.with_lock("temp_lock", fn -> :ok end)
    end

    test "keeps a lock with its holder for as long as the holder is alive" do
      key = "long_held_lock_123"
      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          Lock.with_lock(key, fn ->
            send(parent, :locked)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :locked

      # Backdate the entry far past any lease: a slow holder still has the
      # lock, because handing it on would let two callers overlap.
      long_ago = System.monotonic_time(:millisecond) - 3_600_000
      Lock.put_lock(key, long_ago, pid)

      assert {:error, :refresh_in_progress} = Lock.with_lock(key, fn -> :ok end)

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      eventually(fn -> assert :ok = Lock.with_lock(key, fn -> :ok end) end)
    end

    test "takes over an entry whose holder has died" do
      key = "dead_holder_lock_123"
      {pid, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      # put_lock does not monitor, so only the liveness check can free this.
      Lock.put_lock(key, System.monotonic_time(:millisecond), pid)

      assert :ok = Lock.with_lock(key, fn -> :ok end)
    end

    test "supports backward compatibility for calendar integrations" do
      assert :ok = Lock.with_lock(:google, 999, fn -> :ok end)

      # Should also block the tuple key
      test_pid = self()

      holder =
        spawn_link(fn ->
          Lock.with_lock({:google, 999}, fn ->
            send(test_pid, :locked)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :locked
      assert {:error, :refresh_in_progress} = Lock.with_lock(:google, 999, fn -> :ok end)
      send(holder, :release)
    end
  end
end
