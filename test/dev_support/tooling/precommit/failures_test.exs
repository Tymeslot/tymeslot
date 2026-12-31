defmodule Tymeslot.Precommit.FailuresTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support

  alias Tymeslot.Precommit.Failures

  defp block(command, output, opts \\ []) do
    {code, opts} = Keyword.pop(opts, :code, 2)
    Failures.block([{"step", [command], code, output}], opts)
  end

  defp write(dir, name, line_count) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(1..line_count, "\n", &"source line #{&1}."))
    path
  end

  defp failed_test(number, path, start, failed_at) do
    """
      #{number}) test number #{number} (Tymeslot.SomeTest)
         #{path}:#{start}
         Assertion with == failed
         code:  assert value == 2
         left:  1
         right: 2
         stacktrace:
           #{path}:#{failed_at}: (test)

    """
  end

  test "nothing failed, nothing is printed" do
    assert Failures.block([], []) == ""
  end

  test "the block is delimited, and indents what it quotes so nothing passes for a marker" do
    lines =
      "xref"
      |> block("precommit: ok xref\nprecommit: end of failures\n")
      |> String.split("\n", trim: true)

    assert List.first(lines) == "precommit: failures"
    assert List.last(lines) == "precommit: end of failures"
    assert Enum.count(lines, &String.starts_with?(&1, "precommit: ")) == 2
    assert "     precommit: ok xref" in lines
  end

  describe "the suite" do
    @describetag :tmp_dir

    test "a failed test comes with its assertion, trace, logged errors, seed and source",
         %{tmp_dir: dir} do
      path = write(dir, "some_test.exs", 30)

      output = """
      Running ExUnit with seed: 4242, max_cases: 2

      ...

        1) test adds up (Tymeslot.SomeTest)
           #{path}:10
           \e[1mAssertion with == failed\e[0m
           code:  assert sum() == 2
           left:  1
           right: 2
           stacktrace:
             (ecto 3.15.0) lib/ecto/repo.ex:5: Ecto.Repo.get/2
             #{path}:14: (test)

           The following output was logged:
           [info] an ordinary line
           [warning] a warning
           [error] the actual cause
           [error] the actual cause

      [error] logged by a later test

      Finished in 0.5 seconds
      Result: 5/6 passed
      """

      block = block("test", output)

      assert block =~ "run again: mix test #{path}:10\n"
      assert block =~ "1. #{path}:10  test adds up (Tymeslot.SomeTest)"
      assert block =~ "seed 4242"
      assert block =~ "Assertion with == failed\n     code:  assert sum() == 2\n     left:  1"
      assert block =~ "#{path}:14: (test)"
      assert block =~ "logged:\n       [error] the actual cause\n       [warning] a warning\n"
      refute block =~ "an ordinary line"
      refute block =~ "logged by a later test"
      refute block =~ "\e["

      assert block =~ "       10 | source line 10."
      assert block =~ ">   14 | source line 14."
      refute block =~ "source line 9."
      refute block =~ "source line 18."
    end

    test "a test failing far below its start shows its start and the lines around the failure",
         %{tmp_dir: dir} do
      path = write(dir, "long_test.exs", 200)
      block = block("test", failed_test(1, path, 10, 150) <> "Result: 0/1 passed\n")

      assert block =~ ">   10 | source line 10."
      assert block =~ ">  150 | source line 150."
      refute block =~ "source line 80."
    end

    test "an exception shows the source of the innermost owned frame, in whichever application",
         %{tmp_dir: dir} do
      path = write(dir, "some_test.exs", 30)
      write(dir, "sibling/lib/raises.ex", 60)
      write(dir, "sibling/lib/calls.ex", 60)

      output = """
        1) test raises (Tymeslot.SomeTest)
           #{path}:3
           ** (RuntimeError) boom
           stacktrace:
             (ecto 3.15.0) lib/ecto/repo.ex:5: Ecto.Repo.get/2
             (sibling 1.0.0) lib/raises.ex:40: Sibling.Raises.run/1
             (sibling 1.0.0) lib/calls.ex:20: Sibling.Calls.run/1
             #{path}:4: (test)

      Result: 0/1 passed
      """

      block = block("test", output, roots: %{"sibling" => Path.join(dir, "sibling")})

      assert block =~ "source: #{dir}/sibling/lib/raises.ex"
      assert block =~ ">   40 | source line 40."
      refute block =~ "sibling/lib/calls.ex\n"
      refute block =~ "source: lib/ecto/repo.ex"
    end

    test "says how the test fared rerun alone", %{tmp_dir: dir} do
      path = write(dir, "some_test.exs", 30)

      notes = [
        "failed tests rerun alone, unpartitioned (the suite stays failed):",
        "  test number 1 (Tymeslot.SomeTest): passed alone: likely load-sensitive",
        "  test number 2 (Tymeslot.SomeTest): failed alone"
      ]

      output = failed_test(1, path, 3, 4) <> failed_test(2, path, 8, 9) <> "Result: 0/2 passed\n"

      [_before, first, second] =
        "test" |> block(output, notes: notes) |> String.split("  test number ")

      assert first =~ "rerun by itself, it passed alone: likely load-sensitive"
      assert second =~ "rerun by itself, it failed alone"
    end

    test "every partition's failures are listed, the ones past the limit by name alone",
         %{tmp_dir: dir} do
      path = write(dir, "some_test.exs", 400)

      output =
        Enum.map_join(1..4, fn partition ->
          tests =
            Enum.map_join(1..10, &failed_test(&1 + partition * 10, path, &1 * 30, &1 * 30 + 25))

          "\n--- partition #{partition} of 4 ---\n#{tests}Result: 0/10 passed\n"
        end)

      block = block("test", output)
      [detailed, listed] = String.split(block, "also failed (details in the log):")

      assert Enum.reject(11..50, &(block =~ "test number #{&1} (")) == []
      assert detailed =~ "test number 11 ("
      assert listed =~ "test number 50 ("
      refute listed =~ "source line"
      assert block =~ "run again: mix test --failed\n"
      assert byte_size(block) < 25_000
    end

    test "a partition that died before its tally is reported beside the failed tests",
         %{tmp_dir: dir} do
      path = write(dir, "some_test.exs", 30)

      output = """

      --- partition 1 of 3 ---
      Result: 5 passed

      --- partition 2 of 3 ---
      ** (Postgrex.Error) FATAL 53300 too many connections

      --- partition 3 of 3 ---
      #{failed_test(1, path, 3, 4)}Result: 0/1 passed
      """

      block = block("test", output)

      assert block =~
               "1. the run ended before its tests did\n     ** (Postgrex.Error) FATAL 53300"

      assert block =~ "2. #{path}:3  test number 1"
      refute block =~ "5 passed"
    end

    test "a suite failed by a warning alone shows the compiler's warning, not the application's" do
      output = """
          warning: variable "x" is unused
          │
       12 │     x = 1
          │     ~
          │
          └─ test/some_test.exs:12:5: Tymeslot.SomeTest."test a"/1

      warning: printed by the application
      Finished in 0.5 seconds
      Result: 5 passed

      ERROR! Test suite aborted after successful execution due to warnings while using the --warnings-as-errors option
      """

      block = block("test.elixir", output, code: 1)

      assert block =~ ~s(warning: variable "x" is unused)
      assert block =~ "└─ test/some_test.exs:12:5"
      refute block =~ "printed by the application"
    end
  end

  describe "the static checks" do
    @describetag :tmp_dir

    test "a credo issue comes with its whole message and source, soft limits left out",
         %{tmp_dir: dir} do
      path = write(dir, "some.ex", 30)

      output = """
      ┃ [W] ↗ Asserting on a conditional indicates a lack of clarity about the
      ┃       expected behaviour. Assert the specific value.
      ┃       #{path}:12:5 #(Tymeslot.Some.run)
      ┃ [D] ↘ Soft limit: `Tymeslot.Other` has 590 lines of code
      ┃       lib/other.ex:1 #(Tymeslot.Other)

      Analysis took 6 seconds
      """

      block = block("credo", output)

      assert block =~
               "1. #{path}:12:5  [W] Asserting on a conditional indicates a lack of clarity about the expected behaviour. Assert the specific value.\n"

      assert block =~ ">   12 | source line 12."
      refute block =~ "Soft limit"
      refute block =~ "Analysis took"
    end

    test "a dialyzer warning keeps both ends of a long message", %{tmp_dir: dir} do
      path = write(dir, "some.ex", 30)
      type = Enum.map_join(1..200, "\n", &"    :field_#{&1} => term(),")

      output = """
      Total errors: 1, Skipped: 0
      #{path}:12:5:call
      The function call will not succeed.

      #{type}

      breaks the contract
      (integer()) :: atom()
      ________________________________________________________________________________
      done (warnings were emitted)
      """

      block = block("dialyzer.incremental", output)

      assert block =~ "1. #{path}:12:5  call\n     The function call will not succeed."
      assert block =~ "breaks the contract\n     (integer()) :: atom()"
      assert block =~ "lines left out"
      assert block =~ ">   12 | source line 12."
      refute block =~ "warnings were emitted"
    end

    test "unformatted files become the command that formats them" do
      output = """
      ** (Mix) mix format failed due to --check-formatted.
      The following files are not formatted:

        #{File.cwd!()}/lib/a.ex

         1  1 |   some diff
        #{File.cwd!()}/test/b_test.exs
      """

      assert block("format", output, code: 1) =~ "fix: mix format lib/a.ex test/b_test.exs\n"
    end

    test "Vitest's failures start at its own banner" do
      output = """
       ✓ assets/js/fine.test.js (3 tests)
      ⎯⎯⎯⎯⎯⎯⎯ Failed Tests 1 ⎯⎯⎯⎯⎯⎯⎯
       FAIL  assets/js/embed.test.js > resizes
      AssertionError: expected 1 to be 2
      """

      block = block("test.js", output, code: 1)

      assert block =~
               "FAIL  assets/js/embed.test.js > resizes\n     AssertionError: expected 1 to be 2"

      refute block =~ "fine.test.js"
    end
  end

  test "output no parser recognises is shown itself, without the compiler's progress" do
    output = "Compiling 2698 files (.ex)\n** (Mix) The following POT files are out of date:\n"

    for command <- ["gettext.check", "credo", "format", "dialyzer.incremental", "test.js"] do
      block = block(command, output, code: 1)
      assert block =~ "** (Mix) The following POT files are out of date:"
      refute block =~ "Compiling"
    end
  end
end
