defmodule Tymeslot.Security.RateLimitTest do
  # async: false: the restart test kills the limiter's table, which every
  # rate-limited test shares.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Tymeslot.Security.RateLimit

  @moduletag :security
  @moduletag sync: :global_state

  @second 1_000_000

  setup do
    {:ok, key: "rate-limit-test:#{System.unique_integer([:positive])}", t0: now()}
  end

  describe "every hit counts" do
    test "two hits in the same microsecond are both charged", %{key: key, t0: t0} do
      assert RateLimit.hit(key, 60_000, 1, t0) == {:allow, 1}
      assert {:deny, _wait} = RateLimit.hit(key, 60_000, 1, t0)
      assert RateLimit.get(key, 60_000) == 2
    end

    test "a concurrent burst is allowed no more than the limit", %{key: key} do
      results =
        1..50
        |> Task.async_stream(fn _i -> RateLimit.hit(key, 60_000, 10) end, max_concurrency: 50)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &match?({:allow, _count}, &1)) <= 10
    end
  end

  describe "the sliding window" do
    test "a hit stops counting exactly one window after it was made", %{key: key, t0: t0} do
      assert RateLimit.hit(key, 1_000, 1, t0) == {:allow, 1}
      assert RateLimit.hit(key, 1_000, 1, t0 + @second) == {:allow, 1}
    end

    test "a hit still counts until its window has passed", %{key: key, t0: t0} do
      assert RateLimit.hit(key, 1_000, 1, t0) == {:allow, 1}
      assert {:deny, _wait} = RateLimit.hit(key, 1_000, 1, t0 + @second - 1)
    end

    test "a refusal says how long until a retry is allowed", %{key: key, t0: t0} do
      fill = fn key ->
        for step <- 0..2,
            do: {:allow, _count} = RateLimit.hit(key, 60_000, 3, t0 + step * @second)

        RateLimit.hit(key, 60_000, 3, t0 + 3 * @second)
      end

      # Four kept hits expire at 60, 61, 62 and 63 s; a retry brings its own,
      # so two of them must have gone: the retry is allowed from 61 s.
      assert fill.(key) == {:deny, 58_000}
      refused_at = t0 + 3 * @second

      assert RateLimit.hit(key, 60_000, 3, refused_at + 58_000 * 1000) == {:allow, 3}

      sooner = key <> ":sooner"
      assert fill.(sooner) == {:deny, 58_000}
      assert {:deny, _wait} = RateLimit.hit(sooner, 60_000, 3, refused_at + 57_999 * 1000)
    end
  end

  describe "retry_after/2" do
    test "names the same wait a refusal does, without charging", %{key: key, t0: t0} do
      RateLimit.hit(key, 60_000, 1, t0)
      assert {:deny, wait} = RateLimit.hit(key, 60_000, 1, t0)

      assert RateLimit.retry_after(key, 1) in (wait - 1)..wait
      assert length(RateLimit.entries(key)) == 2
    end

    # A bucket cleared between a refusal's count and its read of the rows
    # leaves nothing to wait for; the refusal shares this path.
    test "is nothing for an empty bucket, whatever the limit", %{key: key} do
      assert RateLimit.retry_after(key, 3) == 0
      assert RateLimit.retry_after(key, 0) == 0
    end

    test "is nothing while a hit would still fit", %{key: key} do
      RateLimit.hit(key, 60_000, 3)
      assert RateLimit.retry_after(key, 3) == 0
    end
  end

  describe "a flood past the limit" do
    test "stays refused while it lasts, holding no more than limit + 1 hits", %{key: key, t0: t0} do
      # One hit every 100 ms for five seconds against 3 per second: had refused
      # hits not counted, three of them would get through in every second.
      results =
        for step <- 0..49 do
          at = t0 + step * div(@second, 10)
          result = RateLimit.hit(key, 1_000, 3, at)
          assert length(RateLimit.entries(key)) <= 4
          {step, result}
        end

      assert for({step, {:allow, _count}} <- results, do: step) == [0, 1, 2]
    end

    test "ends one window after the hits stop", %{key: key, t0: t0} do
      last = t0 + 49 * div(@second, 10)

      for step <- 0..49, do: RateLimit.hit(key, 1_000, 3, t0 + step * div(@second, 10))

      assert RateLimit.hit(key, 1_000, 3, last + @second) == {:allow, 1}
    end
  end

  describe "clearing" do
    test "clear/1 drops one bucket and leaves the others", %{key: key, t0: t0} do
      other = key <> ":other"
      RateLimit.hit(key, 60_000, 5, t0)
      RateLimit.hit(other, 60_000, 5, t0)

      assert RateLimit.clear(key) == :ok

      assert RateLimit.entries(key) == []
      assert [{^t0, _expires_at}] = RateLimit.entries(other)
    end

    test "the periodic sweep drops expired hits from every bucket", %{key: key, t0: t0} do
      other = key <> ":other"
      live = key <> ":live"
      RateLimit.hit(key, 1_000, 5, t0 - 2 * @second)
      RateLimit.hit(other, 1_000, 5, t0 - 2 * @second)
      RateLimit.hit(live, 60_000, 5, t0)

      assert RateLimit.sweep(t0) >= 2

      assert RateLimit.entries(key) == []
      assert RateLimit.entries(other) == []
      assert [{^t0, _expires_at}] = RateLimit.entries(live)
    end
  end

  describe "scopes" do
    # A process with no `$callers` belongs to a scope of its own, as an
    # application process does; another test's process looks the same.
    defp in_another_scope(fun) do
      parent = self()
      spawn(fn -> send(parent, {:other_scope, fun.()}) end)
      assert_receive {:other_scope, result}
      result
    end

    test "a bucket is shared by the test and the processes it starts", %{key: key, t0: t0} do
      assert RateLimit.hit(key, 60_000, 1, t0) == {:allow, 1}
      assert {:deny, _wait} = Task.await(Task.async(fn -> RateLimit.hit(key, 60_000, 1, t0) end))
    end

    test "another scope's hits on the same key are its own", %{key: key, t0: t0} do
      assert RateLimit.hit(key, 60_000, 1, t0) == {:allow, 1}
      assert in_another_scope(fn -> RateLimit.hit(key, 60_000, 1, t0) end) == {:allow, 1}
      assert RateLimit.get(key, 60_000) == 1
    end

    test "clear_all/0 clears the calling scope's buckets only", %{key: key, t0: t0} do
      test_pid = self()

      other =
        spawn(fn ->
          RateLimit.hit(key, 60_000, 5, t0)
          send(test_pid, :hit)

          receive do
            :read -> send(test_pid, {:entries, RateLimit.entries(key)})
          end
        end)

      assert_receive :hit
      RateLimit.hit(key, 60_000, 5, t0)

      assert RateLimit.clear_all() == :ok

      assert RateLimit.entries(key) == []
      send(other, :read)
      assert_receive {:entries, [{^t0, _expires_at}]}
    end
  end

  describe "when the table's owner restarts" do
    test "checks and clears succeed in the gap and buckets work again after it", %{key: key} do
      supervisor = Process.whereis(Tymeslot.Supervisor)
      owner = Process.whereis(RateLimit)
      ref = Process.monitor(owner)

      # Holding the supervisor keeps the owner down until the test lets it
      # restart, so the gap cannot close before the checks land in it.
      :ok = :sys.suspend(supervisor)

      log =
        try do
          Process.exit(owner, :kill)
          assert_receive {:DOWN, ^ref, :process, ^owner, :killed}

          capture_log([level: :warning], fn ->
            assert RateLimit.hit(key, 60_000, 1) == {:allow, 0}
            assert RateLimit.hit(key, 60_000, 1) == {:allow, 0}
            assert RateLimit.get(key, 60_000) == 0
            assert RateLimit.clear(key) == :ok
          end)
        after
          :sys.resume(supervisor)
        end

      assert length(String.split(log, "Rate limit table missing")) == 2,
             "expected the gap to be logged exactly once, got: #{log}"

      # The supervisor handles the owner's exit before this call, so the
      # owner is back once it returns.
      _state = :sys.get_state(supervisor)
      assert Process.whereis(RateLimit) not in [nil, owner]

      assert RateLimit.hit(key, 60_000, 1) == {:allow, 1}
      assert {:deny, _wait} = RateLimit.hit(key, 60_000, 1)
    end
  end

  describe "take/3" do
    test "charges every hit at once when they fit", %{key: key, t0: t0} do
      assert RateLimit.take([{key, 60_000, 5}], 3, t0) == :ok
      assert RateLimit.get(key, 60_000) == 3
    end

    test "fills a bucket to exactly its limit, and refuses one more", %{key: key, t0: t0} do
      assert RateLimit.take([{key, 60_000, 5}], 5, t0) == :ok
      assert RateLimit.take([{key, 60_000, 5}], 1, t0) == {:deny, 0}
      assert RateLimit.get(key, 60_000) == 5
    end

    test "refuses whole and charges nothing when they do not all fit", %{key: key, t0: t0} do
      :ok = RateLimit.take([{key, 60_000, 5}], 3, t0)

      assert RateLimit.take([{key, 60_000, 5}], 3, t0) == {:deny, 2}
      assert RateLimit.get(key, 60_000) == 3
    end

    test "a refused take leaves every bucket as it was", %{key: key, t0: t0} do
      other = key <> ":day"
      buckets = [{key, 60_000, 5}, {other, 86_400_000, 2}]
      :ok = RateLimit.take(buckets, 1, t0)
      rows_before = {RateLimit.entries(key), RateLimit.entries(other)}

      assert RateLimit.take(buckets, 2, t0) == {:deny, 1}

      assert RateLimit.available(buckets, t0) == 1
      assert {RateLimit.entries(key), RateLimit.entries(other)} == rows_before
    end

    test "one full bucket refuses for all of them, naming the tightest room", %{
      key: key,
      t0: t0
    } do
      wide = key <> ":wide"
      tight = key <> ":tight"
      :ok = RateLimit.take([{tight, 60_000, 3}], 2, t0)

      assert RateLimit.take([{wide, 60_000, 10}, {tight, 60_000, 3}], 2, t0) == {:deny, 1}
      assert RateLimit.get(wide, 60_000) == 0
      assert RateLimit.get(tight, 60_000) == 2
    end

    test "taking nothing charges nothing", %{key: key, t0: t0} do
      assert RateLimit.take([{key, 60_000, 5}], 0, t0) == :ok
      assert RateLimit.get(key, 60_000) == 0
    end

    test "hits taken stop counting one window later", %{key: key, t0: t0} do
      :ok = RateLimit.take([{key, 1_000, 2}], 2, t0)

      assert RateLimit.take([{key, 1_000, 2}], 1, t0 + @second - 1) == {:deny, 0}
      assert RateLimit.take([{key, 1_000, 2}], 2, t0 + @second) == :ok
    end

    # Another take's rows landing between this take's check and its insert,
    # staged without timing: the bucket is named twice, so the take's check
    # sees room for one in each, and its own second row then plays the
    # racer's, leaving the bucket over its limit once both are in.
    test "a take that finds the bucket overfilled after its insert withdraws its rows", %{
      key: key,
      t0: t0
    } do
      :ok = RateLimit.take([{key, 60_000, 3}], 2, t0)

      assert RateLimit.take([{key, 60_000, 3}, {key, 60_000, 3}], 1, t0) == {:deny, 0}
      assert RateLimit.get(key, 60_000) == 2
      assert RateLimit.take([{key, 60_000, 3}], 1, t0) == :ok
    end

    test "takers racing for the last unit never overfill the bucket", %{key: key, t0: t0} do
      for round <- 1..25 do
        bucket = {"#{key}:#{round}", 60_000, 1}

        # Tasks, so the racers share the test's scope (Tymeslot.ProcessScope).
        racers =
          for _racer <- 1..8 do
            Task.async(fn ->
              receive do
                :go -> RateLimit.take([bucket], 1, t0)
              end
            end)
          end

        Enum.each(racers, &send(&1.pid, :go))
        results = Task.await_many(racers)

        assert Enum.count(results, &(&1 == :ok)) <= 1
        assert Enum.reject(results, &(&1 in [:ok, {:deny, 0}])) == []
        assert RateLimit.get(elem(bucket, 0), 60_000) == Enum.count(results, &(&1 == :ok))
      end
    end
  end

  describe "release/3" do
    test "hands back the hits a take charged, in every bucket", %{key: key, t0: t0} do
      other = key <> ":day"
      buckets = [{key, 60_000, 5}, {other, 86_400_000, 4}]
      :ok = RateLimit.take(buckets, 1, t0)
      :ok = RateLimit.take(buckets, 3, t0)

      assert RateLimit.release(buckets, 3, t0) == :ok

      assert RateLimit.available(buckets, t0) == 3
      assert length(RateLimit.entries(key)) == 1
      assert length(RateLimit.entries(other)) == 1
    end

    test "never takes a bucket below empty", %{key: key, t0: t0} do
      :ok = RateLimit.take([{key, 60_000, 5}], 2, t0)

      assert RateLimit.release([{key, 60_000, 5}], 4, t0) == :ok

      assert RateLimit.entries(key) == []
    end

    test "handing back nothing changes nothing", %{key: key, t0: t0} do
      :ok = RateLimit.take([{key, 60_000, 5}], 2, t0)

      assert RateLimit.release([{key, 60_000, 5}], 0, t0) == :ok

      assert length(RateLimit.entries(key)) == 2
    end
  end

  describe "available/2" do
    test "is the room in the tightest bucket, and charges nothing", %{key: key, t0: t0} do
      wide = key <> ":wide"
      tight = key <> ":tight"
      :ok = RateLimit.take([{tight, 60_000, 3}], 2, t0)

      assert RateLimit.available([{wide, 60_000, 10}, {tight, 60_000, 3}], t0) == 1
      assert RateLimit.get(wide, 60_000) == 0
      assert RateLimit.get(tight, 60_000) == 2
    end

    test "is zero, not negative, for a bucket a flood pushed past its limit", %{
      key: key,
      t0: t0
    } do
      for _i <- 1..3, do: RateLimit.hit(key, 60_000, 1, t0)

      assert RateLimit.available([{key, 60_000, 1}], t0) == 0
    end
  end

  defp now, do: RateLimit.now()
end
