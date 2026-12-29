defmodule Tymeslot.Precommit.RunnerTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support

  import ExUnit.CaptureIO

  alias Tymeslot.Precommit.Runner

  @ansi ~r/\e\[[0-9;]*m/

  defp stub(exit_codes) do
    fn args, _env -> {"", Map.fetch!(exit_codes, args)} end
  end

  # `Mix.shell().info/1` colours its output whenever it is attached to a
  # terminal, which splits markers such as "ok      " from the step name with a
  # reset sequence. Assert on the plain text so a run in a terminal and a piped
  # run (CI) agree.
  defp capture_plain(fun), do: fun |> capture_io() |> String.replace(@ansi, "")

  describe "run/3" do
    test "all-pass steps report ok and return :ok" do
      steps = [{"a", ["a"], :dev}, {"b", ["b"], :dev}, {"c", ["c"], :test}]
      cmd_fun = stub(%{["a"] => 0, ["b"] => 0, ["c"] => 0})

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false, cmd: cmd_fun) == :ok
        end)

      assert output =~ "ok      a"
      assert output =~ "ok      b"
      assert output =~ "ok      c"
      refute output =~ "skipped"
    end

    test "a mid-list failure keeps going and collects both results" do
      steps = [{"a", ["a"], :dev}, {"b", ["b"], :dev}, {"c", ["c"], :dev}]
      cmd_fun = stub(%{["a"] => 0, ["b"] => 1, ["c"] => 0})

      output =
        capture_plain(fn ->
          assert catch_exit(Runner.run(steps, false, cmd: cmd_fun)) == {:shutdown, 1}
        end)

      assert output =~ "ok      a"
      assert output =~ "failed  b (1)"
      assert output =~ "ok      c"
    end

    test "a barrier (compile) failure yields the skipped marker and drops remaining steps" do
      steps = [{"compile", ["compile"], :dev}, {"credo", ["credo"], :dev}]
      cmd_fun = stub(%{["compile"] => 1, ["credo"] => 0})

      output =
        capture_plain(fn ->
          assert catch_exit(Runner.run(steps, false, cmd: cmd_fun)) == {:shutdown, 1}
        end)

      assert output =~ "failed  compile (1)"
      assert output =~ "skipped remaining steps: the build is broken"
      refute output =~ "credo"
    end

    test "a second compile step (e.g. a different MIX_ENV) is also a barrier" do
      steps = [
        {"compile", ["compile"], :dev},
        {"compile (test)", ["compile"], :test},
        {"credo", ["credo"], :dev}
      ]

      cmd_fun = fn
        ["compile"], :dev -> {"", 0}
        ["compile"], :test -> {"", 1}
        ["credo"], :dev -> {"", 0}
      end

      output =
        capture_plain(fn ->
          assert catch_exit(Runner.run(steps, false, cmd: cmd_fun)) == {:shutdown, 1}
        end)

      assert output =~ "ok      compile"
      assert output =~ "failed  compile (test) (1)"
      assert output =~ "skipped remaining steps: the build is broken"
      refute output =~ "ok      credo"
    end

    test "fail_fast?: true stops at the first failure" do
      steps = [{"a", ["a"], :dev}, {"b", ["b"], :dev}, {"c", ["c"], :dev}]
      cmd_fun = stub(%{["a"] => 1, ["b"] => 0, ["c"] => 0})

      output =
        capture_plain(fn ->
          assert catch_exit(Runner.run(steps, true, cmd: cmd_fun)) == {:shutdown, 1}
        end)

      assert output =~ "failed  a (1)"
      refute output =~ "==> b"
      refute output =~ "==> c"
      refute output =~ "skipped"
    end
  end

  describe "run/3 with steps left out on purpose" do
    test "lists each skipped step with its reason after the steps that ran" do
      steps = [{"credo", ["credo"], :dev}]
      cmd_fun = stub(%{["credo"] => 0})

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false,
                   cmd: cmd_fun,
                   skipped: [{"sobelow", "no web code changed"}]
                 ) == :ok
        end)

      assert output =~ ~r/ok      credo\n  not run  sobelow \(no web code changed\)/
    end

    test "lists the steps left out for the same reason on one line" do
      output =
        capture_plain(fn ->
          assert Runner.run([], false,
                   skipped: [
                     {"xref", "left out by --only"},
                     {"sobelow", "no web code changed"},
                     {"js", "left out by --only"}
                   ]
                 ) == :ok
        end)

      assert output =~
               "  not run  xref, js (left out by --only)\n  not run  sobelow (no web code changed)\n"
    end

    test "says beside a step's result what it was narrowed to" do
      steps = [{"credo", ["credo"], :dev}, {"xref", ["xref"], :dev}]

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false,
                   cmd: stub(%{["credo"] => 0, ["xref"] => 0}),
                   details: %{"credo" => "1 file (changed since the pass at 12:03)"}
                 ) == :ok
        end)

      assert output =~
               "ok      credo: 1 file (changed since the pass at 12:03)\n  ok      xref\n"
    end

    test "an empty run with everything skipped passes" do
      output =
        capture_plain(fn ->
          assert Runner.run([], false, skipped: [{"test", "no change reaches it"}]) == :ok
        end)

      assert output =~ "not run  test (no change reaches it)"
    end
  end

  describe "run/3 with the suite in the background" do
    test "the suite runs while the static checks do" do
      test_pid = self()

      steps = [
        {"compile", ["compile"], :dev},
        {"test", ["test"], :test},
        {"credo", ["credo"], :dev}
      ]

      # Both block until released, and the test releases them only once both
      # have reported starting, so the run can only finish if the suite and
      # credo were genuinely in flight at the same time.
      capture_fun = fn [name], _env, _extra_env ->
        send(test_pid, {:started, name, self()})

        receive do
          :release -> {"#{name} output\n", 0}
        end
      end

      output =
        capture_plain(fn ->
          runner =
            Task.async(fn ->
              Runner.run(steps, false, cmd: stub(%{["compile"] => 0}), capture: capture_fun)
            end)

          assert_receive {:started, first, first_pid}, 1_000
          assert_receive {:started, second, second_pid}, 1_000
          assert Enum.sort([first, second]) == ["credo", "test"]

          send(first_pid, :release)
          send(second_pid, :release)
          assert Task.await(runner) == :ok
        end)

      assert output =~ "ok      test"
      assert output =~ "ok      credo"
      assert output =~ "test output"
    end

    test "the summary keeps the declared order, not the order results arrived" do
      steps = [
        {"compile", ["compile"], :dev},
        {"test", ["test"], :test},
        {"dialyzer", ["dialyzer.incremental"], :dev}
      ]

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false,
                   cmd: stub(%{["compile"] => 0}),
                   capture: fn args, _env, _extra_env ->
                     {"", Map.fetch!(%{["test"] => 0, ["dialyzer.incremental"] => 0}, args)}
                   end
                 ) == :ok
        end)

      summary = output |> String.split("Summary") |> List.last()

      assert [_compile, "test", "dialyzer"] =
               Enum.map(Regex.scan(~r/ok\s+(\S+)/, summary), &List.last/1)
    end

    test "a failing suite is reported and fails the run" do
      steps = [{"compile", ["compile"], :dev}, {"test", ["test"], :test}]

      output =
        capture_plain(fn ->
          assert catch_exit(
                   Runner.run(steps, false,
                     cmd: stub(%{["compile"] => 0}),
                     capture: fn ["test"], :test, [] -> {"1 test, 1 failure\n", 2} end
                   )
                 ) == {:shutdown, 1}
        end)

      assert output =~ "failed  test (2)"
      assert output =~ "1 test, 1 failure"
    end

    test "a broken build never starts the suite" do
      steps = [{"compile", ["compile"], :dev}, {"test", ["test"], :test}]

      capture_fun = fn _args, _env, _extra_env ->
        flunk("the suite ran against a build that does not compile")
      end

      output =
        capture_plain(fn ->
          assert catch_exit(
                   Runner.run(steps, false, cmd: stub(%{["compile"] => 1}), capture: capture_fun)
                 ) == {:shutdown, 1}
        end)

      assert output =~ "failed  compile (1)"
      assert output =~ "skipped remaining steps: the build is broken"
    end

    test "--fail-fast runs everything in sequence" do
      steps = [
        {"compile", ["compile"], :dev},
        {"credo", ["credo"], :dev},
        {"test", ["test"], :test}
      ]

      capture_fun = fn _args, _env, _extra_env ->
        flunk("--fail-fast must not run a step concurrently")
      end

      output =
        capture_plain(fn ->
          assert Runner.run(steps, true,
                   cmd: stub(%{["compile"] => 0, ["credo"] => 0, ["test"] => 0}),
                   capture: capture_fun
                 ) == :ok
        end)

      assert output =~ "ok      credo"
      assert output =~ "ok      test"
    end
  end

  describe "run/3 with the static checks running concurrently" do
    test "the static checks after the compile barriers overlap each other" do
      test_pid = self()

      steps = [
        {"compile", ["compile"], :dev},
        {"credo", ["credo"], :dev},
        {"sobelow", ["sobelow"], :dev}
      ]

      # Each check reports that it started and then blocks until released. The
      # test releases them only once both have reported, so a runner that ran
      # them one after the other never gets the second report.
      capture_fun = fn [name], :dev, [] ->
        send(test_pid, {:started, name, self()})

        receive do
          :release -> {"#{name} output\n", 0}
        end
      end

      output =
        capture_plain(fn ->
          runner =
            Task.async(fn ->
              Runner.run(steps, false, cmd: stub(%{["compile"] => 0}), capture: capture_fun)
            end)

          assert_receive {:started, first, first_pid}, 1_000
          assert_receive {:started, second, second_pid}, 1_000
          assert Enum.sort([first, second]) == ["credo", "sobelow"]

          send(first_pid, :release)
          send(second_pid, :release)
          assert Task.await(runner) == :ok
        end)

      assert output =~ "credo output"
      assert output =~ "sobelow output"
      assert output =~ "ok      credo"
      assert output =~ "ok      sobelow"
    end

    test "a step that writes the build finishes before the concurrent checks start" do
      test_pid = self()

      steps = [
        {"compile", ["compile"], :dev},
        {"gettext", ["gettext.check"], :dev},
        {"credo", ["credo"], :dev}
      ]

      # gettext runs in the calling process, so a credo already in flight would
      # have reported by the time the refutation's window closes.
      cmd_fun = fn
        ["compile"], :dev ->
          {"", 0}

        ["gettext.check"], :dev ->
          refute_receive :credo_started, 200
          {"", 0}
      end

      capture_fun = fn ["credo"], :dev, [] ->
        send(test_pid, :credo_started)
        {"", 0}
      end

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false, cmd: cmd_fun, capture: capture_fun) == :ok
        end)

      assert_received :credo_started
      assert output =~ "ok      gettext"
    end

    test "a failing concurrent check is reported with its output and fails the run" do
      steps = [
        {"compile", ["compile"], :dev},
        {"credo", ["credo"], :dev},
        {"sobelow", ["sobelow"], :dev}
      ]

      capture_fun = fn
        ["credo"], :dev, _extra_env -> {"2 issues found\n", 4}
        ["sobelow"], :dev, [] -> {"", 0}
      end

      output =
        capture_plain(fn ->
          assert catch_exit(
                   Runner.run(steps, false, cmd: stub(%{["compile"] => 0}), capture: capture_fun)
                 ) == {:shutdown, 1}
        end)

      assert output =~ "2 issues found"
      assert output =~ "failed  credo (4)"
      assert output =~ "ok      sobelow"
    end

    test "every failed step's failures close the run, those streamed as they ran included" do
      steps = [
        {"compile", ["compile"], :dev},
        {"gettext", ["gettext.check"], :dev},
        {"credo", ["credo"], :dev},
        {"xref", ["xref"], :dev},
        {"test", ["test"], :test}
      ]

      cmd_fun = fn
        ["compile"], :dev -> {"compiled\n", 0}
        ["gettext.check"], :dev -> {"a stale catalogue\n", 1}
      end

      capture_fun = fn
        ["credo"], :dev, _extra_env -> {"┃ [W] ↗ A weak assertion\n┃       lib/a.ex:7 #(A)\n", 4}
        ["xref"], :dev, _extra_env -> {"nothing wrong\n", 0}
        ["test"], :test, _extra_env -> {"the database is gone\n", 1}
      end

      output =
        capture_plain(fn ->
          assert catch_exit(Runner.run(steps, false, cmd: cmd_fun, capture: capture_fun)) ==
                   {:shutdown, 1}
        end)

      [_before, after_summary] = String.split(output, "\nSummary\n")
      [_summary, failures] = String.split(after_summary, "\nprecommit: failures\n")

      assert failures =~ "gettext (1): mix gettext.check\n\n  1. output\n     a stale catalogue"
      assert failures =~ "1. lib/a.ex:7  [W] A weak assertion"
      assert failures =~ "the database is gone"
      refute failures =~ "nothing wrong"
      refute failures =~ "compiled"
      assert String.ends_with?(failures, "\nprecommit: end of failures\n")
    end

    test "a passing run prints no failures block" do
      output =
        capture_plain(fn ->
          Runner.run([{"compile", ["compile"], :dev}], false, cmd: stub(%{["compile"] => 0}))
        end)

      refute output =~ "precommit: failures"
    end

    test "a passing step's soft-limit warnings are announced and repeated after the summary" do
      steps = [{"compile", ["compile"], :dev}, {"credo", ["credo"], :dev}]

      credo_output = """
      ┃ [D] ↘ Soft limit: `Tymeslot.Meetings` has 590 lines of code (warns over
      ┃       550, fails over 650). Split it into smaller, more focused modules, or file a
      ┃       lib/tymeslot/meetings.ex:1 #(Tymeslot.Meetings)
      ┃ [D] ↘ Soft limit: `Tymeslot.Profiles` has 600 lines of code (warns over
      ┃       lib/tymeslot/profiles.ex:1 #(Tymeslot.Profiles)
      """

      output =
        capture_plain(fn ->
          assert Runner.run(steps, false,
                   cmd: stub(%{["compile"] => 0}),
                   capture: fn ["credo"], :dev, [] -> {credo_output, 0} end
                 ) == :ok
        end)

      assert output =~ "\nprecommit: warn credo (2)\n"
      [_before, after_summary] = String.split(output, "\nSummary\n")
      [_steps, warnings] = String.split(after_summary, "\nWarnings  (not failing the run)\n")

      assert String.split(warnings, "\n", trim: true) == [
               "  warn    credo: Soft limit: `Tymeslot.Meetings` has 590 lines of code (warns over",
               "  warn    credo: Soft limit: `Tymeslot.Profiles` has 600 lines of code (warns over"
             ]
    end

    test "a run without warnings prints no warnings section" do
      steps = [{"compile", ["compile"], :dev}, {"credo", ["credo"], :dev}]

      output =
        capture_plain(fn ->
          Runner.run(steps, false,
            cmd: stub(%{["compile"] => 0}),
            capture: fn ["credo"], :dev, [] -> {"no issues\n", 0} end
          )
        end)

      refute output =~ "warn"
      refute output =~ "Warnings"
    end
  end

  # Each static check is a BEAM of its own, starting one scheduler per allowed
  # core on top of the partitions already sized to those cores. Losing the cap
  # would not fail anything, only oversubscribe the run again, so it is pinned
  # here on the environment each check is started with.
  describe "run/3 with the static checks beside the suite" do
    test "caps each check's schedulers, dialyzer's included" do
      test_pid = self()

      steps = [
        {"compile", ["compile"], :dev},
        {"test", ["test"], :test},
        {"credo", ["credo"], :dev},
        {"dialyzer", ["dialyzer.incremental"], :dev}
      ]

      capture_fun = fn [command | _rest], _env, extra_env ->
        send(test_pid, {:env, command, Map.new(extra_env)})
        {"", 0}
      end

      capture_plain(fn ->
        assert Runner.run(steps, false, cmd: stub(%{["compile"] => 0}), capture: capture_fun) ==
                 :ok
      end)

      cap = min(2, System.schedulers_online())
      assert_received {:env, "credo", %{"ERL_FLAGS" => credo_flags}}
      assert credo_flags =~ ~r/\+S #{cap}:#{cap}$/
      assert_received {:env, "dialyzer.incremental", %{"ERL_FLAGS" => dialyzer_flags}}
      dialyzer_cap = Runner.beside_suite_dialyzer_schedulers(System.schedulers_online())
      assert dialyzer_flags =~ ~r/\+S #{dialyzer_cap}:#{dialyzer_cap}$/
      assert_received {:env, "test", suite_env}
      assert suite_env == %{}
    end

    # The marker is how a dialyzer waiting for memory learns that the suite is
    # over; one left behind would hold it back for good.
    @tag :tmp_dir
    test "the suite's marker exists exactly while the suite runs", %{tmp_dir: tmp_dir} do
      marker = Path.join(tmp_dir, "marker")
      test_pid = self()

      capture_fun = fn ["test"], :test, _extra_env ->
        send(test_pid, {:during, File.exists?(marker)})
        {"", 0}
      end

      capture_plain(fn ->
        Runner.run([{"compile", ["compile"], :dev}, {"test", ["test"], :test}], false,
          cmd: stub(%{["compile"] => 0}),
          capture: capture_fun,
          suite_marker: marker
        )
      end)

      assert_received {:during, true}
      refute File.exists?(marker)
    end
  end

  describe "run/3 reporting each step as it finishes" do
    test "prints a plain result line per step, at the start of its own line" do
      steps = [{"a", ["a"], :dev}, {"b", ["b"], :dev}]

      output =
        capture_io(fn ->
          catch_exit(Runner.run(steps, false, cmd: stub(%{["a"] => 0, ["b"] => 3})))
        end)

      assert output =~ ~r/^precommit: ok a$/m
      assert output =~ ~r/^precommit: failed b \(3\)$/m
    end

    test "the suite reports as soon as it finishes, while the static checks still run" do
      test_pid = self()
      device = spawn_link(fn -> forward_io(test_pid) end)

      steps = [
        {"compile", ["compile"], :dev},
        {"test", ["test"], :test},
        {"credo", ["credo"], :dev}
      ]

      # credo holds the run open until the test has seen the suite's line, so
      # the run can only finish if that line arrives while credo is in flight.
      capture_fun = fn
        ["test"], :test, [] ->
          {"", 0}

        ["credo"], :dev, _extra_env ->
          send(test_pid, {:credo_started, self()})

          receive do
            :release -> {"", 0}
          end
      end

      runner =
        Task.async(fn ->
          Process.group_leader(self(), device)
          Runner.run(steps, false, cmd: stub(%{["compile"] => 0}), capture: capture_fun)
        end)

      assert_receive {:credo_started, credo_pid}, 1_000
      assert_receive {:io, "precommit: ok test\n"}, 1_000

      send(credo_pid, :release)
      assert Task.await(runner) == :ok
      assert_receive {:io, "precommit: ok credo\n"}
    end

    test "the suite's output follows as soon as it finishes, in one write with its header" do
      test_pid = self()
      device = spawn_link(fn -> forward_io(test_pid) end)

      steps = [
        {"compile", ["compile"], :dev},
        {"test", ["test"], :test},
        {"credo", ["credo"], :dev}
      ]

      capture_fun = fn
        ["test"], :test, [] ->
          {"1 test, 1 failure\n", 2}

        ["credo"], :dev, _extra_env ->
          send(test_pid, {:credo_started, self()})

          receive do
            :release -> {"credo output\n", 0}
          end
      end

      runner =
        Task.async(fn ->
          Process.group_leader(self(), device)

          catch_exit(
            Runner.run(steps, false, cmd: stub(%{["compile"] => 0}), capture: capture_fun)
          )
        end)

      assert_receive {:credo_started, credo_pid}, 1_000
      assert_receive {:io, "precommit: failed test (2)\n"}, 1_000

      # One write carrying both the header and the output is what keeps a
      # concurrent step's block from landing between them.
      block = receive_write_containing("1 test, 1 failure")
      assert String.replace(block, @ansi, "") =~ ~r/\A\n==> test\b.*\n1 test, 1 failure\n\z/s

      send(credo_pid, :release)
      assert Task.await(runner) == {:shutdown, 1}
    end
  end

  defp receive_write_containing(text) do
    receive do
      {:io, chars} -> if chars =~ text, do: chars, else: receive_write_containing(text)
    after
      1_000 -> flunk("no write containing #{inspect(text)} arrived")
    end
  end

  # A minimal IO device that hands every write to the test process as it
  # happens, which `capture_io/1` cannot: it only returns the output once the
  # function it wraps has returned.
  defp forward_io(test_pid) do
    receive do
      {:io_request, from, ref, request} ->
        with {:put_chars, _encoding, chars} <- request do
          send(test_pid, {:io, IO.chardata_to_string(chars)})
        end

        send(from, {:io_reply, ref, :ok})
        forward_io(test_pid)
    end
  end
end
