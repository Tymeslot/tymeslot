defmodule Tymeslot.Precommit.TestDurationsTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :tmp_dir

  alias Tymeslot.Precommit.TestDurations
  alias Tymeslot.Precommit.TestDurations.Formatter

  defp sync(seconds), do: %{seconds: seconds, async: false}
  defp async(seconds), do: %{seconds: seconds, async: true}

  defp write_store(dir, durations) do
    path = Path.join(dir, "_build/test_durations.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(durations))
  end

  defp touch(dir, paths) do
    for path <- paths do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, "")
    end
  end

  describe "split/3" do
    test "gives each file to the partition with the least time so far, longest first" do
      durations = %{"a" => sync(10.0), "b" => sync(7.0), "c" => sync(4.0), "d" => sync(3.0)}

      # Dealt out in path order this would be a+c (14s) against b+d (10s).
      assert durations |> Map.keys() |> TestDurations.split(2, durations) |> Enum.sort() ==
               [["a", "d"], ["b", "c"]]
    end

    test "pairs the partition with the most sync time with the one with the least async time" do
      durations = %{
        "s1" => sync(10.0),
        "s2" => sync(4.0),
        "a1" => async(5.0),
        "a2" => async(1.0)
      }

      assert durations |> Map.keys() |> TestDurations.split(2, durations) |> Enum.sort() ==
               [["a1", "s2"], ["a2", "s1"]]
    end

    test "counts a file with no recorded time as a sync file of median length" do
      durations = %{"a" => sync(9.0), "b" => sync(8.0), "c" => sync(1.0), "d" => sync(2.0)}

      # Weighed at the median, 8s, the newcomer is placed second and joins b.
      assert Enum.sort(TestDurations.split(["a", "b", "c", "d", "new"], 2, durations)) ==
               [["a", "c", "d"], ["b", "new"]]
    end

    test "never returns an empty partition" do
      durations = %{"a" => sync(1.0)}

      assert TestDurations.split(["a"], 4, durations) == [["a"]]
    end
  end

  describe "partition_args/3" do
    test "without recorded durations, leaves the dealing to `mix test --partitions`", %{
      tmp_dir: dir
    } do
      partitions = TestDurations.partition_args(["test", "--warnings-as-errors"], 2, dir)

      assert length(partitions) == 2

      for {args, _env} <- partitions do
        assert hd(args) == "test"
        assert "--warnings-as-errors" in args
        assert Enum.take(args, -2) == ["--partitions", "2"]
      end

      assert Enum.map(partitions, fn {_args, env} -> env end) == [
               [{"PRECOMMIT_TEST_DURATIONS", Path.join(dir, "_build/test_durations.1.json")}],
               [{"PRECOMMIT_TEST_DURATIONS", Path.join(dir, "_build/test_durations.2.json")}]
             ]
    end

    test "with recorded durations, names each partition's files and records through the formatter",
         %{tmp_dir: dir} do
      touch(dir, ~w[test/a_test.exs test/b_test.exs test/c_test.exs test/support/helper.ex])

      write_store(dir, %{
        "test/a_test.exs" => %{"seconds" => 10.0, "async" => false},
        "test/b_test.exs" => %{"seconds" => 6.0, "async" => false},
        "test/c_test.exs" => %{"seconds" => 5.0, "async" => false}
      })

      partitions =
        TestDurations.partition_args(["test", "--include", "migrations"], 2, dir)

      files =
        for {args, _env} <- partitions, do: Enum.filter(args, &String.ends_with?(&1, ".exs"))

      # The whole suite under the project's test paths, and nothing from test/support.
      assert Enum.sort(files) == [["test/a_test.exs"], ["test/b_test.exs", "test/c_test.exs"]]

      for {args, _env} <- partitions do
        assert Enum.take(args, 3) == ["test", "--include", "migrations"]
        assert ["--formatter", inspect(Formatter)] in Enum.chunk_every(args, 2, 1)
        refute "--partitions" in args
      end
    end

    test "splits only the files a narrowed run names", %{tmp_dir: dir} do
      touch(dir, ~w[test/a_test.exs test/b_test.exs test/c_test.exs])

      write_store(dir, %{
        "test/a_test.exs" => %{"seconds" => 10.0, "async" => false},
        "test/b_test.exs" => %{"seconds" => 6.0, "async" => false}
      })

      partitions =
        TestDurations.partition_args(["test", "test/a_test.exs", "test/b_test.exs"], 2, dir)

      files =
        for {args, _env} <- partitions, do: Enum.filter(args, &String.ends_with?(&1, ".exs"))

      assert Enum.sort(files) == [["test/a_test.exs"], ["test/b_test.exs"]]
    end

    test "falls back to `--partitions` when a switch makes the file arguments unclear", %{
      tmp_dir: dir
    } do
      touch(dir, ~w[test/a_test.exs])
      write_store(dir, %{"test/a_test.exs" => %{"seconds" => 1.0, "async" => false}})

      partitions = TestDurations.partition_args(["test", "--seed", "0"], 2, dir)

      for {args, _env} <- partitions do
        assert Enum.take(args, -2) == ["--partitions", "2"]
      end
    end
  end

  describe "record/2" do
    test "merges what the partitions recorded, keeps files not run, removes the partition files",
         %{tmp_dir: dir} do
      write_store(dir, %{
        "test/a_test.exs" => %{"seconds" => 10.0, "async" => false},
        "test/kept_test.exs" => %{"seconds" => 2.0, "async" => true}
      })

      partition = Path.join(dir, "_build/test_durations.1.json")

      File.write!(
        partition,
        JSON.encode!(%{"test/a_test.exs" => %{"seconds" => 12.5, "async" => false}})
      )

      assert TestDurations.record(2, dir) == :ok

      assert dir |> Path.join("_build/test_durations.json") |> File.read!() |> JSON.decode!() ==
               %{
                 "test/a_test.exs" => %{"seconds" => 12.5, "async" => false},
                 "test/kept_test.exs" => %{"seconds" => 2.0, "async" => true}
               }

      refute File.exists?(partition)
    end
  end

  describe "Formatter" do
    test "writes each file's wall time if sync and its tests' total if async", %{tmp_dir: dir} do
      path = Path.join(dir, "durations.json")
      {:ok, formatter} = GenServer.start_link(Formatter, test_durations: path)

      sync_module = %ExUnit.TestModule{
        name: SyncTest,
        file: Path.join(File.cwd!(), "test/sync_test.exs"),
        tests: [%ExUnit.Test{tags: %{async: false}, time: 1}]
      }

      async_module = %ExUnit.TestModule{
        name: AsyncTest,
        file: Path.join(File.cwd!(), "test/async_test.exs"),
        tests: [
          %ExUnit.Test{tags: %{async: true}, time: 1_500_000},
          %ExUnit.Test{tags: %{async: true}, time: 500_000}
        ]
      }

      for event <- [
            {:module_started, sync_module},
            {:module_started, async_module},
            {:module_finished, async_module},
            {:module_finished, sync_module},
            {:suite_finished, %{}}
          ],
          do: GenServer.cast(formatter, event)

      GenServer.stop(formatter)

      assert %{
               "test/async_test.exs" => %{"seconds" => 2.0, "async" => true},
               "test/sync_test.exs" => %{"seconds" => sync_seconds, "async" => false}
             } = path |> File.read!() |> JSON.decode!()

      assert is_float(sync_seconds) and sync_seconds >= 0.0
    end

    test "writes nothing without a file to write to", %{tmp_dir: dir} do
      {:ok, formatter} = GenServer.start_link(Formatter, test_durations: nil)
      GenServer.cast(formatter, {:suite_finished, %{}})
      GenServer.stop(formatter)

      assert File.ls!(dir) == []
    end
  end
end
