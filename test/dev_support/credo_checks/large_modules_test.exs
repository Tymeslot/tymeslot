Code.require_file(
  "dev_support/credo_checks/large_modules.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.LargeModulesTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.LargeModules
  alias Tymeslot.Precommit.Runner

  @moduletag :dev_support

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  # A module of exactly `lines` lines of code: `defmodule`, filler functions, `end`.
  defp module_of(lines) do
    body = Enum.map_join(1..(lines - 2), "\n", &"  def f#{&1}, do: #{&1}")

    "defmodule Tymeslot.Meetings do\n#{body}\nend"
    |> to_source_file("lib/tymeslot/meetings.ex")
  end

  defp run(lines),
    do: run_check(module_of(lines), LargeModules, max_lines: 10, hard_max_lines: 15)

  test "a module at the soft limit is not flagged" do
    10 |> run() |> refute_issues()
  end

  test "a module over the soft limit warns without failing the run" do
    run(11)
    |> assert_issue(fn issue ->
      assert issue.exit_status == 0
      assert issue.message =~ "Soft limit: `Tymeslot.Meetings` has 11 lines of code"
      assert issue.message =~ "(warns over 10, fails over 15)"
    end)
  end

  test "a module at the hard limit still only warns" do
    run(15) |> assert_issue(fn issue -> assert issue.exit_status == 0 end)
  end

  test "a module over the hard limit fails the run" do
    run(16)
    |> assert_issue(fn issue ->
      assert issue.exit_status == 2
      assert issue.message =~ "has 16 lines of code, which exceeds the hard limit of 15"
      refute issue.message =~ "Soft limit"
    end)
  end

  describe "what counts as a line of code" do
    # 8 lines of code with `extra` added inside the module, against a limit of
    # 8, so one more line that counts is reported.
    defp run_with(extra) do
      body = Enum.map_join(1..6, "\n", &"  def f#{&1}, do: #{&1}")

      "defmodule Tymeslot.Meetings do\n#{extra}\n#{body}\nend"
      |> to_source_file("lib/tymeslot/meetings.ex")
      |> run_check(LargeModules, max_lines: 8, hard_max_lines: 100)
    end

    test "a line of code more is reported" do
      "  @limit 1" |> run_with() |> assert_issue()
    end

    test "blank lines and comment lines do not count" do
      "\n  # One.\n\n  # Two.\n" |> run_with() |> refute_issues()
    end

    test "code with a comment after it counts" do
      "  @limit 1 # in days" |> run_with() |> assert_issue()
    end

    test "documentation does not count, however it is written" do
      for doc <- [
            ~s(  @moduledoc """\n  One.\n\n  Two.\n  """),
            ~s(  @doc ~S"""\n  One.\n  Two.\n  """),
            ~s(  @doc """\n  Up to \#{@limit} days.\n  Two.\n  """),
            ~s(  @typedoc "One.\n  Two."),
            ~s(  @doc false)
          ] do
        doc |> run_with() |> refute_issues()
      end
    end

    test "the line after a doc still counts" do
      ~s(  @doc """\n  One.\n  """\n  @limit 1) |> run_with() |> assert_issue()
      ~s(  @doc ~S"""\n  One.\n  """\n  @limit 1) |> run_with() |> assert_issue()
    end

    test "a # line inside a string is content, so it counts" do
      # The attribute, the shell comment and the closing delimiter.
      ~s(  @script """\n  # Install\n  """)
      |> run_with()
      |> assert_issue(fn issue -> assert issue.message =~ "has 11 lines of code" end)
    end

    test "HEEx counts" do
      ~s(  def render(assigns\), do: ~H"""\n  <p>One</p>\n  """)
      |> run_with()
      |> assert_issue(fn issue -> assert issue.message =~ "has 11 lines of code" end)
    end
  end

  test "the defaults are 550 and 650" do
    module_of(551)
    |> run_check(LargeModules)
    |> assert_issue(fn issue -> assert issue.exit_status == 0 end)

    module_of(651)
    |> run_check(LargeModules)
    |> assert_issue(fn issue -> assert issue.exit_status == 2 end)
  end

  test "the precommit runner recognises the warning prefix" do
    assert Runner.warning_marker() == LargeModules.warning_prefix()
  end
end
