defmodule Tymeslot.Precommit.RunnerPartitionsTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support

  import ExUnit.CaptureIO

  alias Tymeslot.Precommit.Runner

  @ansi ~r/\e\[[0-9;]*m/

  defp stub(exit_codes) do
    fn args, _env -> Map.fetch!(exit_codes, args) end
  end

  # Plain text, so a run in a terminal and a piped run agree (see RunnerTest).
  defp capture_plain(fun), do: fun |> capture_io() |> String.replace(@ansi, "")

  describe "run/3 with a partitioned suite" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      steps = [{"compile", ["compile"], :dev}, {"test", ["test"], :test}]
      %{steps: steps, cmd: stub(%{["compile"] => 0}), dir: dir}
    end

    test "runs one mix test per partition, each numbered and capped, all at once",
         %{steps: steps, cmd: cmd, dir: dir} do
      test_pid = self()

      # Each partition reports and blocks until released, and the test releases
      # them only once all three have reported, so they must overlap.
      capture_fun = fn ["test" | args], :test, extra_env ->
        env = Map.new(extra_env)
        send(test_pid, {:partition, env["MIX_TEST_PARTITION"], env, self(), args})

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
                suite_plan: fn -> %{partitions: 3, schedulers: 4, spare: 1} end,
                durations_dir: dir
              )
            end)

          partitions =
            for _partition <- 1..3 do
              assert_receive {:partition, number, env, pid, args}, 1_000
              send(pid, :release)
              # No durations recorded yet, so Mix deals out the files.
              assert Enum.take(args, -2) == ["--partitions", "3"]
              {number, env}
            end

          assert partitions |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["1", "2", "3"]

          # The first `spare` partitions get one scheduler more.
          for {number, env} <- partitions do
            expected = if number == "1", do: ~r/\+S 5:5$/, else: ~r/\+S 4:4$/
            assert env["ERL_FLAGS"] =~ expected
          end

          assert Task.await(runner) == :ok
        end)

      assert output =~ "3 partitions of 4 schedulers each, 1 with one more"
      assert output =~ "--- partition 1 of 3 ---\npartition 1 ran"
      assert output =~ "--- partition 3 of 3 ---\npartition 3 ran"
      assert output =~ "ok      test"
    end

    test "one failing partition fails the suite", %{steps: steps, cmd: cmd, dir: dir} do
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
                     durations_dir: dir
                   )
                 ) == {:shutdown, 1}
        end)

      assert output =~ "--- partition 2 of 3 ---\n1 failure"
      assert output =~ "failed  test (2)"
      # Mix dealt the files, and deals the same ones again: nothing to keep.
      refute output =~ "Run them again"
    end

    test "with recorded durations, gives each partition its own files and records their times",
         %{cmd: cmd, dir: dir} do
      files = ~w[test/a_test.exs test/b_test.exs test/c_test.exs]

      for file <- files do
        File.mkdir_p!(Path.join(dir, "test"))
        File.write!(Path.join(dir, file), "")
      end

      store = Path.join(dir, "_build/test_durations.json")
      File.mkdir_p!(Path.dirname(store))

      File.write!(
        store,
        JSON.encode!(%{
          "test/a_test.exs" => %{"seconds" => 10.0, "async" => false},
          "test/b_test.exs" => %{"seconds" => 6.0, "async" => false},
          "test/c_test.exs" => %{"seconds" => 5.0, "async" => false}
        })
      )

      test_pid = self()

      # Each partition reports the files it was given and, as the formatter
      # would, a time for each of them.
      capture_fun = fn ["test" | args], :test, extra_env ->
        ran = Enum.filter(args, &String.ends_with?(&1, "_test.exs"))
        send(test_pid, {:ran, ran, args})
        {_key, durations_file} = List.keyfind(extra_env, "PRECOMMIT_TEST_DURATIONS", 0)

        File.write!(
          durations_file,
          JSON.encode!(Map.new(ran, &{&1, %{"seconds" => 1.0, "async" => false}}))
        )

        {"", 0}
      end

      steps = [{"compile", ["compile"], :dev}, {"test", ["test" | files], :test}]

      capture_plain(fn ->
        assert Runner.run(steps, false,
                 cmd: cmd,
                 capture: capture_fun,
                 suite_plan: fn -> %{partitions: 2, schedulers: 1, spare: 0} end,
                 durations_dir: dir
               ) == :ok
      end)

      assert_received {:ran, first, first_args}
      assert_received {:ran, second, second_args}

      assert Enum.sort([first, second]) == [
               ["test/a_test.exs"],
               ["test/b_test.exs", "test/c_test.exs"]
             ]

      refute "--partitions" in (first_args ++ second_args)

      assert store |> File.read!() |> JSON.decode!() ==
               Map.new(files, &{&1, %{"seconds" => 1.0, "async" => false}})

      assert dir |> Path.join("_build") |> File.ls!() == ["test_durations.json"]
    end

    test "a failed partition given its own files keeps them for running again",
         %{cmd: cmd, dir: dir} do
      files = ~w[test/a_test.exs test/b_test.exs]
      File.mkdir_p!(Path.join(dir, "test"))
      Enum.each(files, &File.write!(Path.join(dir, &1), ""))

      File.mkdir_p!(Path.join(dir, "_build"))

      File.write!(
        Path.join(dir, "_build/test_durations.json"),
        JSON.encode!(%{
          "test/a_test.exs" => %{"seconds" => 2.0, "async" => false},
          "test/b_test.exs" => %{"seconds" => 1.0, "async" => false}
        })
      )

      # The partition given a_test.exs fails; the other passes.
      capture_fun = fn args, :test, _extra_env ->
        if "test/a_test.exs" in args, do: {"1 failure\n", 2}, else: {"", 0}
      end

      steps = [
        {"compile", ["compile"], :dev},
        {"test", ["test", "--warnings-as-errors" | files], :test}
      ]

      output =
        capture_plain(fn ->
          assert catch_exit(
                   Runner.run(steps, false,
                     cmd: cmd,
                     capture: capture_fun,
                     suite_plan: fn -> %{partitions: 2, schedulers: 1, spare: 0} end,
                     durations_dir: dir
                   )
                 ) == {:shutdown, 1}
        end)

      [{index, kept}] =
        for index <- [1, 2],
            path = Path.join(dir, "_build/test_partition.#{index}.args"),
            File.exists?(path),
            do: {index, File.read!(path)}

      assert kept == "test --warnings-as-errors test/a_test.exs\n"

      assert output =~
               "1 failure\n\nThis partition's files are in _build/test_partition.#{index}.args"

      assert output =~ "mix $(cat _build/test_partition.#{index}.args) --seed <seed>"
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
end
