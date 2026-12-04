defmodule Tymeslot.Precommit.ThrottleTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :tmp_dir

  alias Tymeslot.Precommit.Throttle

  defp write_stat(dir, periods, throttled) do
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "cpu.stat"), """
    usage_usec 1000
    nr_periods #{periods}
    nr_throttled #{throttled}
    throttled_usec 0
    """)
  end

  defp proc_cgroup(tmp_dir, path) do
    file = Path.join(tmp_dir, "cgroup")
    File.write!(file, "0::#{path}\n")
    file
  end

  describe "sample/2" do
    test "reads the run's own cgroup and every ancestor that has a cpu.stat", %{tmp_dir: tmp} do
      root = Path.join(tmp, "fs")
      write_stat(root, 10, 1)
      write_stat(Path.join(root, "mix.slice"), 20, 2)
      write_stat(Path.join(root, "mix.slice/run.scope"), 30, 3)

      sample = Throttle.sample(root, proc_cgroup(tmp, "/mix.slice/run.scope"))

      assert sample == %{
               Path.join(root, "cpu.stat") => %{periods: 10, throttled: 1},
               Path.join(root, "mix.slice/cpu.stat") => %{periods: 20, throttled: 2},
               Path.join(root, "mix.slice/run.scope/cpu.stat") => %{periods: 30, throttled: 3}
             }
    end

    test "a container's root cgroup is read on its own", %{tmp_dir: tmp} do
      root = Path.join(tmp, "fs")
      write_stat(root, 50, 43)

      assert Throttle.sample(root, proc_cgroup(tmp, "/")) == %{
               Path.join(root, "cpu.stat") => %{periods: 50, throttled: 43}
             }
    end

    test "is empty without cgroup v2 or without a quota's counters", %{tmp_dir: tmp} do
      root = Path.join(tmp, "fs")
      File.mkdir_p!(root)
      File.write!(Path.join(root, "cpu.stat"), "usage_usec 1000\n")

      assert Throttle.sample(root, proc_cgroup(tmp, "/")) == %{}
      assert Throttle.sample(root, Path.join(tmp, "missing")) == %{}
    end
  end

  describe "note/2" do
    test "reports a run throttled in more than a quarter of its periods" do
      before = %{"a" => %{periods: 100, throttled: 10}}
      later = %{"a" => %{periods: 150, throttled: 53}}

      assert Throttle.note(before, later) ==
               "the suite ran CPU-throttled in 86% of its scheduling periods; " <>
                 "rerun a timing-sensitive failure before trusting it"
    end

    test "says nothing at or below a quarter" do
      before = %{"a" => %{periods: 100, throttled: 0}}

      assert Throttle.note(before, %{"a" => %{periods: 200, throttled: 25}}) == nil
      assert Throttle.note(before, %{"a" => %{periods: 200, throttled: 26}}) =~ "26%"
    end

    test "reports the worst of the cgroups sampled" do
      before = %{"slice" => %{periods: 0, throttled: 0}, "scope" => %{periods: 0, throttled: 0}}

      later = %{
        "slice" => %{periods: 100, throttled: 60},
        "scope" => %{periods: 100, throttled: 5}
      }

      assert Throttle.note(before, later) =~ "60%"
    end

    test "says nothing where nothing was sampled or no period passed" do
      assert Throttle.note(%{}, %{}) == nil

      same = %{"a" => %{periods: 100, throttled: 90}}
      assert Throttle.note(same, same) == nil
    end
  end
end
