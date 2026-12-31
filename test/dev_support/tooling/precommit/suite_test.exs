defmodule Tymeslot.Precommit.SuiteTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support

  import ExUnit.CaptureIO

  alias ExUnit.Filters
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.Precommit.Suite

  @ansi ~r/\e\[[0-9;]*m/

  # The suite step as `Tymeslot.Precommit.Runner` runs it through
  # `Tymeslot.Precommit.Suite`: partitioned, its failures gathered and rerun
  # alone, its CPU quota sampled.

  defp stub(exit_codes) do
    fn args, _env -> {"", Map.fetch!(exit_codes, args)} end
  end

  defp capture_plain(fun), do: fun |> capture_io() |> String.replace(@ansi, "")

  # ExUnit's failures manifest, as `mix test` writes it.
  defp write_manifest(path, failures) do
    File.write!(path, :erlang.term_to_binary({1, failures}))
  end

  describe "run/3 with a partitioned suite" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      steps = [{"compile", ["compile"], :dev}, {"test", ["test"], :test}]

      %{
        steps: steps,
        cmd: stub(%{["compile"] => 0}),
        manifest: Path.join(tmp_dir, ".mix_test_failures"),
        dir: tmp_dir
      }
    end

    test "runs one mix test per partition, each numbered and capped, all at once",
         %{steps: steps, cmd: cmd, manifest: manifest, dir: dir} do
      test_pid = self()

      # Each partition reports and blocks until released, and the test releases
      # them only once all three have reported, so they must overlap.
      # No durations are recorded in `dir`, so Mix deals out the files.
      capture_fun = fn ["test" | args], :test, extra_env ->
        assert Enum.take(args, -2) == ["--partitions", "3"]
        env = Map.new(extra_env)
        send(test_pid, {:partition, env["MIX_TEST_PARTITION"], env, self()})

        receive do
          :release -> {"partition #{env["MIX_TEST_PARTITION"]} ran\n", 0}
        end
      end

      output =
        capture_plain(fn ->
          runner =
            Task.async(fn ->
              Runner.run(steps, false,
                cmd: cmd,
                capture: capture_fun,
                suite_plan: fn -> %{partitions: 3, schedulers: 4, spare: 0} end,
                failures_manifest: manifest,
                durations_dir: dir
              )
            end)

          partitions =
            for _partition <- 1..3 do
              assert_receive {:partition, number, env, pid}, 1_000
              send(pid, :release)
              {number, env}
            end

          assert partitions |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["1", "2", "3"]

          for {number, env} <- partitions do
            assert env["ERL_FLAGS"] =~ ~r/\+S 4:4$/
            assert env["MIX_TEST_FAILURES_MANIFEST"] == "#{manifest}.partition#{number}"
          end

          assert Task.await(runner) == :ok
        end)

      assert output =~ "3 partitions of 4 schedulers each"
      assert output =~ "--- partition 1 of 3 ---\npartition 1 ran"
      assert output =~ "--- partition 3 of 3 ---\npartition 3 ran"
      assert output =~ "ok      test"
    end

    test "one failing partition fails the suite", %{
      steps: steps,
      cmd: cmd,
      manifest: manifest,
      dir: dir
    } do
      capture_fun = fn _args, :test, extra_env ->
        case List.keyfind(extra_env, "MIX_TEST_PARTITION", 0) do
          {_key, "2"} -> {"1 failure\n", 2}
          _other -> {"", 0}
        end
      end

      output =
        capture_plain(fn ->
          assert catch_exit(
                   Runner.run(steps, false,
                     cmd: cmd,
                     capture: capture_fun,
                     suite_plan: fn -> %{partitions: 3, schedulers: 2, spare: 0} end,
                     failures_manifest: manifest,
                     durations_dir: dir
                   )
                 ) == {:shutdown, 1}
        end)

      assert output =~ "--- partition 2 of 3 ---\n1 failure"
      assert output =~ "failed  test (2)"
    end

    # Each partition stands in for `mix test` by writing its failures where
    # it was told to; the rerun stands in for `mix test --failed`, passing one
    # test and failing the other.
    test "reruns the failed tests alone once every step is done, and stays failed",
         %{steps: steps, cmd: cmd, manifest: manifest, dir: dir, tmp_dir: tmp_dir} do
      test_pid = self()
      steps = steps ++ [{"credo", ["credo"], :dev}]
      file = Path.join(tmp_dir, "a_test.exs")
      File.write!(file, "")

      capture_fun = fn
        ["credo"], :dev, _extra_env ->
          send(test_pid, :credo_finished)
          {"", 0}

        ["test", "--failed"], :test, extra_env ->
          env = Map.new(extra_env)
          send(test_pid, {:rerun, env})
          write_manifest(env["MIX_TEST_FAILURES_MANIFEST"], %{{A.Test, :"test 2"} => file})
          {"Result: 1/2 passed\nFailed: 1 test\n", 2}

        ["test" | _partition_args], :test, extra_env ->
          env = Map.new(extra_env)
          name = Map.fetch!(%{"1" => :"test 1", "2" => :"test 2"}, env["MIX_TEST_PARTITION"])
          write_manifest(env["MIX_TEST_FAILURES_MANIFEST"], %{{A.Test, name} => file})
          {"1 test, 1 failure\n", 2}
      end

      output =
        capture_plain(fn ->
          assert catch_exit(
                   Runner.run(steps, false,
                     cmd: cmd,
                     capture: capture_fun,
                     suite_plan: fn -> %{partitions: 2, schedulers: 1, spare: 0} end,
                     failures_manifest: manifest,
                     durations_dir: dir
                   )
                 ) == {:shutdown, 1}
        end)

      # Credo had finished before the rerun started.
      {:messages, messages} = Process.info(self(), :messages)

      assert [:credo_finished, {:rerun, env}] =
               Enum.filter(messages, &(&1 == :credo_finished or match?({:rerun, _env}, &1)))

      assert env["MIX_TEST_PARTITION"] == "1"
      assert env["ERL_FLAGS"] =~ ~r/\+S #{System.schedulers_online()}:\d+$/

      assert output =~ "failed  test (2)"
      assert output =~ "test 1 (A.Test): passed alone: likely load-sensitive"
      assert output =~ "test 2 (A.Test): failed alone"

      # `mix test --failed` afterwards still reruns both partitions' failures.
      assert {_files, ids} = Filters.failure_info(manifest)
      assert Enum.sort(ids) == [{A.Test, :"test 1"}, {A.Test, :"test 2"}]
    end

    test "a throttled run says so under the summary and still passes",
         %{steps: steps, cmd: cmd, manifest: manifest, dir: dir} do
      samples = :counters.new(1, [])

      cpu_sample = fn ->
        :counters.add(samples, 1, 1)
        n = :counters.get(samples, 1)
        %{"cpu.stat" => %{periods: n * 100, throttled: n * 90}}
      end

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false,
                   cmd: cmd,
                   capture: fn _args, :test, _extra_env -> {"", 0} end,
                   suite_plan: fn -> %{partitions: 2, schedulers: 1, spare: 0} end,
                   failures_manifest: manifest,
                   durations_dir: dir,
                   cpu_sample: cpu_sample
                 ) == :ok
        end)

      assert output =~ "ok      test"
      assert output =~ "the suite ran CPU-throttled in 90% of its scheduling periods"
    end

    test "no plan runs the suite whole", %{steps: steps, cmd: cmd} do
      output =
        capture_plain(fn ->
          assert Runner.run(steps, false,
                   cmd: cmd,
                   capture: fn ["test"], :test, [] -> {"whole\n", 0} end,
                   suite_plan: fn -> nil end
                 ) == :ok
        end)

      assert output =~ "whole"
      refute output =~ "partition"
    end
  end

  describe "run/4" do
    # `mix test --failed` alone would skip a failed test in a suite the step
    # had to include, such as `migrations`.
    test "keeps the step's tag selection for the rerun" do
      outcome =
        Suite.run(
          ["test", "--include", "migrations", "--exclude", "e2e", "--warnings-as-errors"],
          :test,
          nil,
          capture: fn _args, _env, _extra_env -> {"", 0} end,
          cpu_sample: fn -> %{} end,
          failures_manifest: "unused",
          durations_dir: "unused"
        )

      assert outcome.tag_filters == ["--include", "migrations", "--exclude", "e2e"]
    end
  end

  describe "diagnose/2" do
    @tag :tmp_dir
    test "turns an error raised by the rerun into a line of the summary", %{tmp_dir: tmp} do
      outcome = %{
        command: "test",
        tag_filters: [],
        env: :test,
        output: "",
        code: 2,
        notes: ["a throttle note"],
        failures: %{{A.Test, :"test a"} => "test/a_test.exs"},
        failed_files: ["test/a_test.exs"],
        partitions: %{{A.Test, :"test a"} => 1}
      }

      capture = fn _args, _env, _extra_env ->
        raise File.Error, reason: :enospc, action: "write"
      end

      assert {["a throttle note", line], ""} =
               Suite.diagnose(outcome,
                 capture: capture,
                 failures_manifest: Path.join(tmp, "manifest")
               )

      assert line =~ "failed tests rerun alone: the rerun raised ** (File.Error)"
    end
  end
end
