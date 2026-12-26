defmodule Tymeslot.Precommit.FailedTestsTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :tmp_dir

  alias ExUnit.FailuresManifest
  alias ExUnit.Filters
  alias ExUnit.Test
  alias Tymeslot.Precommit.FailedTests

  # Manifests are written and read with ExUnit's own functions, so a change to
  # its format fails here rather than leaving `mix test --failed` reading
  # nothing after a gate.
  defp write_failures(path, tests) do
    tests
    |> Enum.reduce(FailuresManifest.new(), fn {module, name, file}, manifest ->
      FailuresManifest.put_test(manifest, %Test{
        module: module,
        name: name,
        state: {:failed, []},
        tags: %{file: file}
      })
    end)
    |> FailuresManifest.write!(path)
  end

  defp test_file(tmp_dir, name) do
    path = Path.join(tmp_dir, name)
    File.write!(path, "")
    path
  end

  defp failed_ids(path) do
    {_files, ids} = Filters.failure_info(path)
    ids |> MapSet.to_list() |> Enum.sort()
  end

  # The config and this module each hold the default path; if they drift, the
  # gate gathers its failures where `mix test --failed` never looks.
  describe "default_manifest/0" do
    test "is where the test config points ExUnit unless a run names its own" do
      expected =
        System.get_env(FailedTests.manifest_env()) || FailedTests.default_manifest()

      assert Application.fetch_env!(:ex_unit, :failures_manifest_path) == expected
    end
  end

  describe "gather/2" do
    test "writes every partition's failures where `mix test --failed` reads them",
         %{tmp_dir: tmp} do
      manifest = Path.join(tmp, ".mix_test_failures")
      a = test_file(tmp, "a_test.exs")
      b = test_file(tmp, "b_test.exs")
      write_failures(FailedTests.partition_manifest(manifest, 1), [{A.Test, :"test a", a}])
      write_failures(FailedTests.partition_manifest(manifest, 3), [{B.Test, :"test b", b}])

      assert FailedTests.gather(manifest, [2, 0, 2]) == %{
               {A.Test, :"test a"} => a,
               {B.Test, :"test b"} => b
             }

      assert failed_ids(manifest) == [{A.Test, :"test a"}, {B.Test, :"test b"}]
    end

    test "holds only this run's failures once earlier partition manifests are reset",
         %{tmp_dir: tmp} do
      manifest = Path.join(tmp, ".mix_test_failures")

      write_failures(FailedTests.partition_manifest(manifest, 2), [
        {Old.Test, :"test old", test_file(tmp, "old_test.exs")}
      ])

      FailedTests.reset(manifest, 2)

      assert FailedTests.gather(manifest, [0, 0]) == %{}
      assert failed_ids(manifest) == []
    end

    test "a partition that stopped early makes `mix test --failed` run everything",
         %{tmp_dir: tmp} do
      manifest = Path.join(tmp, ".mix_test_failures")

      write_failures(FailedTests.partition_manifest(manifest, 1), [
        {A.Test, :"test a", test_file(tmp, "a_test.exs")}
      ])

      FailuresManifest.fail_all!(FailedTests.partition_manifest(manifest, 2))

      assert FailedTests.gather(manifest, [2, 2]) == :all
      assert Filters.failure_info(manifest) == :all
    end

    # ExUnit writes the manifest only once the suite has run, so a partition
    # killed mid-run, or whose database setup failed, leaves none behind.
    test "a partition that failed without writing a manifest makes the failures unknown",
         %{tmp_dir: tmp} do
      manifest = Path.join(tmp, ".mix_test_failures")

      write_failures(FailedTests.partition_manifest(manifest, 1), [
        {A.Test, :"test a", test_file(tmp, "a_test.exs")}
      ])

      refute File.exists?(FailedTests.partition_manifest(manifest, 2))

      assert FailedTests.gather(manifest, [2, 137]) == :all
      assert Filters.failure_info(manifest) == :all
    end
  end

  describe "failed_files/2" do
    setup %{tmp_dir: tmp} do
      manifest = Path.join(tmp, ".mix_test_failures")
      a = test_file(tmp, "a_test.exs")

      write_failures(FailedTests.partition_manifest(manifest, 1), [
        {A.Test, :"test a", a},
        {A.Test, :"test b", a}
      ])

      %{manifest: manifest, a: Path.relative_to_cwd(a)}
    end

    test "names each file with a failed test once", %{tmp_dir: tmp, manifest: manifest, a: a} do
      b = test_file(tmp, "b_test.exs")
      write_failures(FailedTests.partition_manifest(manifest, 3), [{B.Test, :"test b", b}])

      assert FailedTests.failed_files(manifest, [2, 0, 2]) == [a, Path.relative_to_cwd(b)]
    end

    # `mix test --warnings-as-errors` exits 3 for failures and warnings together.
    test "is unknown when a partition failed for more than its tests", %{manifest: manifest} do
      assert FailedTests.failed_files(manifest, [3]) == :unknown
      assert FailedTests.failed_files(manifest, [2, 137]) == :unknown
    end

    test "is unknown when a partition failed without a failed test", %{manifest: manifest} do
      write_failures(FailedTests.partition_manifest(manifest, 2), [])

      assert FailedTests.failed_files(manifest, [2, 1]) == :unknown
      assert FailedTests.failed_files(manifest, [2, 2]) == :unknown
    end

    test "is unknown for a failed test that no test file defines",
         %{tmp_dir: tmp, manifest: manifest} do
      shared = test_file(tmp, "shared_case.ex")
      write_failures(FailedTests.partition_manifest(manifest, 2), [{C.Test, :"test c", shared}])

      assert FailedTests.failed_files(manifest, [2, 2]) == :unknown
    end
  end

  describe "rerun/2" do
    setup %{tmp_dir: tmp} do
      a = test_file(tmp, "a_test.exs")
      b = test_file(tmp, "b_test.exs")
      failures = %{{A.Test, :"test a"} => a, {B.Test, :"test b"} => b}
      %{manifest: Path.join(tmp, ".mix_test_failures"), failures: failures, b: b}
    end

    defp rerun_opts(manifest, capture) do
      [
        capture: capture,
        command: "test.elixir",
        tag_filters: ["--include", "migrations"],
        env: :test,
        manifest: manifest,
        partition_base: "_next",
        erl_flags: "+S 9:9"
      ]
    end

    test "reports which failed tests passed alone and which failed again",
         %{manifest: manifest, failures: failures, b: b} do
      test_pid = self()

      # Stands in for `mix test --failed`: A passes alone, B fails again.
      capture = fn args, env, extra_env ->
        send(test_pid, {:rerun, args, env, Map.new(extra_env)})
        rerun_manifest = Map.new(extra_env)["MIX_TEST_FAILURES_MANIFEST"]
        assert failed_ids(rerun_manifest) == [{A.Test, :"test a"}, {B.Test, :"test b"}]
        write_failures(rerun_manifest, [{B.Test, :"test b", b}])
        {"Result: 1/2 passed\nFailed: 1 test\n", 2}
      end

      {lines, output} = FailedTests.rerun(failures, rerun_opts(manifest, capture))

      assert lines == [
               "failed tests rerun alone, unpartitioned (the suite stays failed):",
               "  test a (A.Test): passed alone: likely load-sensitive",
               "  test b (B.Test): failed alone"
             ]

      assert output == "Result: 1/2 passed\nFailed: 1 test\n"
      # The step's tag selection carries over, so a failed test in a suite
      # excluded by default is rerun rather than skipped.
      assert_received {:rerun, ["test.elixir", "--include", "migrations", "--failed"], :test, env}
      assert env["MIX_TEST_PARTITION"] == "1"
      assert env["MIX_TEST_PARTITION_BASE"] == "_next"
      assert env["ERL_FLAGS"] == "+S 9:9"
      refute env["MIX_TEST_FAILURES_MANIFEST"] == manifest
    end

    test "is skipped when PRECOMMIT_RERUN_FAILED turns it off", %{
      manifest: manifest,
      failures: failures
    } do
      capture = fn _args, _env, _extra_env -> flunk("the rerun is switched off") end
      opts = [{:switch, "0"} | rerun_opts(manifest, capture)]

      assert FailedTests.rerun(failures, opts) ==
               {["failed tests not rerun alone: PRECOMMIT_RERUN_FAILED=0"], ""}
    end

    test "a rerun that does not finish in time is abandoned rather than waited on",
         %{manifest: manifest, failures: failures} do
      test_pid = self()

      capture = fn _args, _env, _extra_env ->
        send(test_pid, {:rerun_started, self()})
        receive do: (:never -> :ok)
      end

      opts = [{:timeout, 50} | rerun_opts(manifest, capture)]

      assert FailedTests.rerun(failures, opts) ==
               {["failed tests rerun alone: the rerun did not finish within 50 ms"], ""}

      assert_received {:rerun_started, rerun_pid}
      refute Process.alive?(rerun_pid)
    end

    test "a rerun that never reached its tally is not read as tests failing",
         %{manifest: manifest, failures: failures} do
      capture = fn _args, _env, _extra_env ->
        {"** (DBConnection.ConnectionError) refused\n", 1}
      end

      assert {["failed tests rerun alone: the rerun did not complete (exit 1); " <> _rest],
              _output} =
               FailedTests.rerun(failures, rerun_opts(manifest, capture))
    end

    test "is skipped for a mass failure, which load does not explain", %{
      manifest: manifest,
      tmp_dir: tmp
    } do
      file = test_file(tmp, "many_test.exs")
      failures = Map.new(1..21, &{{Many.Test, &1}, file})
      capture = fn _args, _env, _extra_env -> flunk("a mass failure must not be rerun") end

      assert FailedTests.rerun(failures, rerun_opts(manifest, capture)) ==
               {[
                  "failed tests not rerun alone: 21 tests failed, more than load explains (at most 20)"
                ], ""}
    end

    test "is skipped when the failed tests are unknown or there are none", %{manifest: manifest} do
      capture = fn _args, _env, _extra_env -> flunk("nothing to rerun") end

      assert {[all], ""} = FailedTests.rerun(:all, rerun_opts(manifest, capture))
      assert all =~ "a partition stopped before its tests finished"

      assert {[none], ""} = FailedTests.rerun(%{}, rerun_opts(manifest, capture))
      assert none =~ "no test failed"
    end
  end

  describe "skip_reason/2" do
    test "PRECOMMIT_RERUN_FAILED=0 turns the rerun off", %{tmp_dir: _tmp} do
      failures = %{{A.Test, :"test a"} => "a_test.exs"}

      assert FailedTests.skip_reason(failures, "0") == "PRECOMMIT_RERUN_FAILED=0"
      assert FailedTests.skip_reason(failures, "false") == "PRECOMMIT_RERUN_FAILED=false"
      assert FailedTests.skip_reason(failures, nil) == nil
      assert FailedTests.skip_reason(failures, "1") == nil
    end
  end
end
