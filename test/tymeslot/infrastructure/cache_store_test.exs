defmodule Tymeslot.Infrastructure.CacheStoreTest do
  @moduledoc """
  Tests for `CacheStore`: TTL storage, and the request coalescing that every
  cache miss now goes through in every environment.

  Concurrency here is synchronised by message, never by sleeping: a
  computation announces itself, parks until the test releases it, and the
  test uses that window to line the other callers up behind it. The one place
  the cache's own state is inspected (`waiters_for/2`) is a barrier, not an
  assertion — it is how the test knows a caller is genuinely blocked as a
  waiter rather than about to arrive late and find a cache hit.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Tymeslot.TestHelpers.Eventually

  alias Tymeslot.Infrastructure.CacheStore
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture

  @moduletag :infrastructure
  @moduletag sync: [:logger, :global_state]

  defmodule TestCache do
    use Tymeslot.Infrastructure.CacheStore,
      table_name: :test_cache,
      default_ttl: :timer.seconds(5),
      cleanup_interval: :timer.seconds(5)
  end

  setup do
    start_supervised!(TestCache)
    TestCache.clear_all()
    :ok
  end

  test "get_or_compute caches the value" do
    key = "key1"
    counter = :erlang.unique_integer()

    val1 = TestCache.get_or_compute(key, fn -> {:computed, counter} end)
    val2 = TestCache.get_or_compute(key, fn -> {:computed, :erlang.unique_integer()} end)

    assert val1 == val2
    assert val1 == {:computed, counter}
  end

  test "invalidate removes item from cache" do
    TestCache.get_or_compute("key", fn -> "val" end)
    assert TestCache.get_or_compute("key", fn -> "new" end) == "val"

    TestCache.invalidate("key")
    assert TestCache.get_or_compute("key", fn -> "new" end) == "new"
  end

  test "the computation runs in the calling process, not in a cache-owned one" do
    caller = self()

    TestCache.get_or_compute("ownership", fn ->
      send(caller, {:computed_in, self()})
      :done
    end)

    assert_received {:computed_in, computing_pid}

    # The property the whole design rests on: a computation that queries the
    # database or meets a Mox expectation keeps the caller's sandbox
    # connection and its allowances, because it never leaves the caller.
    assert computing_pid == caller
  end

  test "concurrent misses on one key compute once and all receive that value" do
    key = "stampede"
    caller = self()

    {leader, leader_pid} = claim_lead(key)

    waiters =
      for _index <- 1..4 do
        Task.async(fn ->
          TestCache.get_or_compute(key, fn ->
            send(caller, :waiter_computed)
            :from_waiter
          end)
        end)
      end

    # All four are parked behind the leader before it is allowed to finish, so
    # this is the coalescing path and not four cache hits.
    await_waiters(key, 4)

    send(leader_pid, {:finish, fn -> :from_leader end})

    assert Task.await(leader) == :from_leader
    assert Enum.map(waiters, &Task.await/1) == List.duplicate(:from_leader, 4)
    refute_received :waiter_computed
  end

  describe "lookup telemetry" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :cache, :lookup]])}
    end

    test "a first call is a miss and the next a hit, named by cache", %{ref: ref} do
      assert TestCache.get_or_compute("lookup", fn -> :value end) == :value

      assert_received {[:tymeslot, :cache, :lookup], ^ref, %{count: 1},
                       %{cache: :test_cache, result: :miss}}

      refute_received {[:tymeslot, :cache, :lookup], ^ref, _, _}

      assert TestCache.get_or_compute("lookup", fn -> :other end) == :value

      assert_received {[:tymeslot, :cache, :lookup], ^ref, %{count: 1},
                       %{cache: :test_cache, result: :hit}}

      refute_received {[:tymeslot, :cache, :lookup], ^ref, _, _}
    end

    test "callers that wait on the leader's computation are coalesced, the leader is the miss",
         %{ref: ref} do
      key = "lookup-stampede"

      {leader, leader_pid} = claim_lead(key)

      waiters =
        for _index <- 1..2 do
          Task.async(fn -> TestCache.get_or_compute(key, fn -> :from_waiter end) end)
        end

      await_waiters(key, 2)
      send(leader_pid, {:finish, fn -> :from_leader end})

      assert Task.await(leader) == :from_leader
      Enum.each(waiters, &Task.await/1)

      assert_received {[:tymeslot, :cache, :lookup], ^ref, %{count: 1},
                       %{cache: :test_cache, result: :miss}}

      assert_received {[:tymeslot, :cache, :lookup], ^ref, %{count: 1},
                       %{cache: :test_cache, result: :coalesced}}

      assert_received {[:tymeslot, :cache, :lookup], ^ref, %{count: 1},
                       %{cache: :test_cache, result: :coalesced}}

      refute_received {[:tymeslot, :cache, :lookup], ^ref, _, _}
    end

    test "a computation that fails is still a miss", %{ref: ref} do
      assert TestCache.get_or_compute("lookup-fails", fn -> raise "boom" end) ==
               {:error, :computation_failed}

      assert_received {[:tymeslot, :cache, :lookup], ^ref, %{count: 1},
                       %{cache: :test_cache, result: :miss}}
    end
  end

  test "the leader stores the value before returning, so the next call is a hit" do
    key = "postcondition"

    assert TestCache.get_or_compute(key, fn -> :first end) == :first
    assert CacheStore.lookup(:test_cache, key) == {:ok, :first}
  end

  describe "a failing computation's log line" do
    test "redacts a credential in a thrown reason" do
      LogCapture.with_capture([logger_level: :warning], fn ->
        assert TestCache.get_or_compute("throws", fn -> throw({:denied, "Bearer bt-leak"}) end) ==
                 {:error, :computation_failed}

        %{meta: meta} = LogCapture.await_log("Cache computation failed")
        assert meta.reason =~ ":denied"
        refute meta.reason =~ "bt-leak"
      end)
    end

    test "redacts a credential in a raised exception's message" do
      LogCapture.with_capture([logger_level: :warning], fn ->
        assert TestCache.get_or_compute("raises", fn -> raise "upstream token=tk-leak" end) ==
                 {:error, :computation_failed}

        %{meta: meta} = LogCapture.await_log("Cache computation raised an exception")
        assert meta.exception =~ "upstream"
        refute meta.exception =~ "tk-leak"
      end)
    end
  end

  test "a raising computation resolves to :computation_failed for leader and waiters" do
    key = "crash"

    log =
      capture_log(fn ->
        {leader, leader_pid} = claim_lead(key)

        waiter = Task.async(fn -> TestCache.get_or_compute(key, fn -> :never_called end) end)
        await_waiters(key, 1)

        send(leader_pid, {:finish, fn -> raise "computation blew up" end})

        assert Task.await(leader) == {:error, :computation_failed}
        assert Task.await(waiter) == {:error, :computation_failed}
      end)

    assert log =~ "Cache computation raised an exception"

    # The failure was not cached: the next caller computes again.
    assert TestCache.get_or_compute(key, fn -> :recovered end) == :recovered
  end

  test "a leader that dies mid-computation hands the work to a waiter" do
    key = "promotion"
    caller = self()

    {leader, leader_pid} = claim_lead(key)

    waiter =
      Task.async(fn ->
        TestCache.get_or_compute(key, fn ->
          send(caller, :waiter_computed)
          :from_waiter
        end)
      end)

    await_waiters(key, 1)

    # `Task.async` links, so drop the link before killing or the exit
    # propagates to the test process itself.
    Process.unlink(leader.pid)
    Process.exit(leader_pid, :kill)

    assert Task.await(waiter) == :from_waiter
    assert_received :waiter_computed
    assert TestCache.get_or_compute(key, fn -> :not_recomputed end) == :from_waiter
  end

  test "an error the caller asked not to cache still reaches the waiters" do
    key = "transient"

    {leader, leader_pid} = claim_lead(key, cache_errors: false)

    waiter =
      Task.async(fn ->
        TestCache.get_or_compute(key, fn -> :never_called end, :timer.seconds(5),
          cache_errors: false
        )
      end)

    await_waiters(key, 1)

    send(leader_pid, {:finish, fn -> {:error, :calendar_unavailable} end})

    assert Task.await(leader) == {:error, :calendar_unavailable}
    assert Task.await(waiter) == {:error, :calendar_unavailable}

    # Not stored, so the very next request retries rather than replaying it.
    assert TestCache.get_or_compute(key, fn -> :retried end) == :retried
  end

  describe "invalidating a key while it is being computed" do
    # The computation read the world as it was before the invalidation, so
    # its value must not outlive it: a booking that just took a slot calls
    # `invalidate_for_user/1`, and a range computed a moment earlier would
    # otherwise keep offering that slot for the whole TTL.
    test "the value computed before the invalidation is not stored" do
      key = "superseded"

      {leader, leader_pid} = claim_lead(key)
      TestCache.invalidate(key)

      send(leader_pid, {:finish, fn -> :stale end})
      assert Task.await(leader) == :stale

      assert TestCache.get_or_compute(key, fn -> :fresh end) == :fresh
    end

    test "a caller arriving afterwards computes afresh instead of joining it" do
      key = "rejoin"

      {leader, leader_pid} = claim_lead(key)
      early = Task.async(fn -> TestCache.get_or_compute(key, fn -> :never_called end) end)
      await_waiters(key, 1)

      TestCache.invalidate(key)

      # Not parked behind the superseded computation, which is still running.
      late = Task.async(fn -> TestCache.get_or_compute(key, fn -> :fresh end) end)
      assert Task.yield(late, 2_000) == {:ok, :fresh}

      send(leader_pid, {:finish, fn -> :stale end})
      assert Task.await(leader) == :stale
      # It asked before the invalidation, so the computation it waited on answers it.
      assert Task.await(early) == :stale

      # The fresh value is the one that stays cached.
      assert TestCache.get_or_compute(key, fn -> :recomputed end) == :fresh
    end

    test "invalidate_pattern detaches the computations whose keys it matches" do
      matching = {:range, 1, :today}
      other = {:range, 2, :today}

      {matching_leader, matching_pid} = claim_lead(matching)
      {other_leader, other_pid} = claim_lead(other)

      TestCache.invalidate_pattern({:range, 1, :_})

      send(matching_pid, {:finish, fn -> :stale end})
      send(other_pid, {:finish, fn -> :current end})
      assert Task.await(matching_leader) == :stale
      assert Task.await(other_leader) == :current

      assert TestCache.get_or_compute(matching, fn -> :fresh end) == :fresh
      assert TestCache.get_or_compute(other, fn -> :recomputed end) == :current
    end

    test "invalidating while the cache is restarting does not crash the caller" do
      # Callers invalidate after committing a change; the table is owned by
      # the cache process, so with the process down there is nothing to drop.
      stop_supervised!(TestCache)

      assert TestCache.invalidate("anything") == true
      assert TestCache.invalidate_pattern({:range, :_}) == true
    end

    test "a superseded leader that dies hands over without storing" do
      key = "superseded-promotion"

      {leader, leader_pid} = claim_lead(key)
      waiter = Task.async(fn -> TestCache.get_or_compute(key, fn -> :from_waiter end) end)
      await_waiters(key, 1)

      TestCache.invalidate(key)

      Process.unlink(leader.pid)
      Process.exit(leader_pid, :kill)

      assert Task.await(waiter) == :from_waiter
      assert TestCache.get_or_compute(key, fn -> :fresh end) == :fresh
    end
  end

  # Starts a caller that wins the computation for `key` and parks inside its
  # computation until told what to return. Returns the task and the pid the
  # computation is running in — the same pid, which is the point.
  defp claim_lead(key, opts \\ []) do
    caller = self()

    task =
      Task.async(fn ->
        TestCache.get_or_compute(
          key,
          fn ->
            send(caller, {:leading, self()})

            receive do
              {:finish, produce} -> produce.()
            end
          end,
          :timer.seconds(5),
          opts
        )
      end)

    assert_receive {:leading, leader_pid}
    assert leader_pid == task.pid

    {task, leader_pid}
  end

  defp await_waiters(key, count) do
    eventually(
      fn -> assert length(waiters_for(key)) == count end,
      message: "expected #{count} caller(s) to be blocked waiting on #{inspect(key)}"
    )
  end

  defp waiters_for(key) do
    TestCache
    |> :sys.get_state()
    |> Map.fetch!(:pending)
    |> Map.get(key, %{waiters: []})
    |> Map.fetch!(:waiters)
  end
end
