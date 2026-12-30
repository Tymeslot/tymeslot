defmodule Tymeslot.Precommit.FlakyTestsTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :tmp_dir

  import ExUnit.CaptureIO

  alias Tymeslot.Precommit.FlakyTests
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.Precommit.Timings

  @slow {{A.Test, :"test slow"}, "test/a_test.exs"}
  @other {{B.Test, :"test other"}, "test/b_test.exs"}

  setup %{tmp_dir: dir} do
    %{ledger: Path.join(dir, "state/flaky.jsonl")}
  end

  defp lines(path),
    do: path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

  test "records each test with its file, date and partition", %{ledger: ledger} do
    assert FlakyTests.record([@slow, @other], %{{A.Test, :"test slow"} => 3}, ledger) == []

    assert [slow, other] = lines(ledger)

    assert %{
             "repo" => "tymeslot",
             "test" => "test slow",
             "module" => "A.Test",
             "file" => "test/a_test.exs",
             "partition" => 3
           } = slow

    assert {:ok, at, 0} = DateTime.from_iso8601(slow["at"])
    assert DateTime.diff(DateTime.utc_now(), at) in 0..60
    assert other["partition"] == nil
  end

  test "names a test from its third time on, and no other", %{ledger: ledger} do
    assert FlakyTests.record([@slow], %{}, ledger) == []
    assert FlakyTests.record([@slow, @other], %{}, ledger) == []

    assert [line] = FlakyTests.record([@slow, @other], %{}, ledger)
    assert line =~ "3 times since #{Date.utc_today()}: test slow (A.Test, test/a_test.exs)"

    # The slow test did not fail in this run, so its record is not repeated.
    assert [line] = FlakyTests.record([@other], %{}, ledger)
    assert line =~ "3 times since"
    assert line =~ "test other (B.Test"
  end

  test "dates a recurring test from its first record, in its own repository",
       %{ledger: ledger} do
    File.mkdir_p!(Path.dirname(ledger))

    earlier =
      for {at, repo} <- [
            {"2026-02-03T10:00:00Z", "tymeslot"},
            {"2026-01-02T10:00:00Z", "tymeslot"},
            {"2025-01-01T10:00:00Z", "another_app"}
          ] do
        JSON.encode!(%{at: at, repo: repo, module: "A.Test", test: "test slow"})
      end

    # The last line was cut short by a run that died while writing it.
    File.write!(ledger, Enum.join(earlier ++ [~s|{"at": "2024|], "\n") <> "\n")

    assert [line] = FlakyTests.record([@slow], %{}, ledger)
    assert line =~ "3 times since 2026-01-02"
  end

  test "a ledger that cannot be written is reported, not raised", %{tmp_dir: dir} do
    assert [line] = FlakyTests.record([@slow], %{}, dir)
    assert line =~ "flaky tests not recorded"
  end

  # Two partitions with one failed test each; rerun alone, only the second
  # fails again.
  defp run_gate(dir) do
    file = Path.join(dir, "a_test.exs")
    File.write!(file, "")
    names = %{"1" => :"test 1", "2" => :"test 2"}

    capture = fn args, :test, extra_env ->
      env = Map.new(extra_env)

      failed =
        if List.last(args) == "--failed", do: "2", else: Map.fetch!(env, "MIX_TEST_PARTITION")

      failures = %{{A.Test, names[failed]} => file}
      File.write!(env["MIX_TEST_FAILURES_MANIFEST"], :erlang.term_to_binary({1, failures}))
      {"Result: 0/1 passed\n", 2}
    end

    steps = [{"compile", ["compile"], :dev}, {"test", ["test"], :test}]
    timings = Timings.start([], path: Path.join(dir, "timings.jsonl"))

    capture_io(fn ->
      assert catch_exit(
               Runner.run(
                 steps,
                 false,
                 Timings.instrument(timings, steps,
                   cmd: fn ["compile"], :dev -> {"", 0} end,
                   capture: capture,
                   suite_plan: fn -> %{partitions: 2, schedulers: 1, spare: 0} end,
                   failures_manifest: Path.join(dir, "manifest"),
                   durations_dir: dir
                 )
               )
             ) == {:shutdown, 1}
    end)
  end

  test "the gate records what passed alone beside its timings, and reports the third time",
       %{tmp_dir: dir} do
    refute run_gate(dir) =~ "times since"
    refute run_gate(dir) =~ "times since"
    assert run_gate(dir) =~ "3 times since #{Date.utc_today()}: test 1 (A.Test"

    recorded = dir |> Path.join("precommit_flaky_tests.jsonl") |> lines()
    assert Enum.map(recorded, &{&1["test"], &1["partition"]}) == List.duplicate({"test 1", 1}, 3)
  end
end
