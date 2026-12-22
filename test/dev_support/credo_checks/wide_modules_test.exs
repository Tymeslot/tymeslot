for check <- ~w(large_modules wide_modules) do
  Code.require_file("dev_support/credo_checks/#{check}.ex", Path.join(__DIR__, "../../.."))
end

defmodule CredoChecks.WideModulesTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.WideModules
  alias Tymeslot.Precommit.Runner

  @moduletag :dev_support

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  defp run(body, opts \\ []) do
    "defmodule Tymeslot.Meetings do\n#{body}\nend"
    |> to_source_file("lib/tymeslot/meetings.ex")
    |> run_check(WideModules, Keyword.merge([max_public_functions: 2], opts))
  end

  defp functions(count), do: Enum.map_join(1..count, "\n", &"def f#{&1}, do: #{&1}")

  test "a module at the limit is not flagged" do
    2 |> functions() |> run() |> refute_issues()
  end

  test "a module over the limit warns without failing the run" do
    functions(3)
    |> run()
    |> assert_issue(fn issue ->
      assert issue.exit_status == 0

      assert issue.message =~
               "Soft limit: `Tymeslot.Meetings` has 3 public functions (warns over 2)"

      assert String.starts_with?(issue.message, Runner.warning_marker())
    end)
  end

  test "the default limit is 30" do
    run_default = fn count ->
      "defmodule Tymeslot.Meetings do\n#{functions(count)}\nend"
      |> to_source_file("lib/tymeslot/meetings.ex")
      |> run_check(WideModules)
    end

    30 |> run_default.() |> refute_issues()
    31 |> run_default.() |> assert_issue()
  end

  test "the clauses of one function count once, and each arity by itself" do
    clauses = """
    def f(value, opts \\\\ [])
    def f(nil, _opts), do: nil
    def f(value, _opts) when is_binary(value), do: value
    def g, do: 1
    """

    clauses |> run() |> refute_issues()
    (clauses <> "def g(value), do: value") |> run() |> assert_issue()
  end

  test "private functions, macros and delegates do not count" do
    (functions(2) <>
       """

       defp hidden, do: 1
       defmacro macro, do: 1
       defdelegate list(user_id), to: Tymeslot.Meetings.Listing
       """)
    |> run()
    |> refute_issues()
  end

  test "behaviour callbacks do not count, their later clauses included" do
    callbacks = """
    @impl Phoenix.LiveView
    @doc false
    def handle_event("a", _params, socket), do: {:noreply, socket}
    def handle_event("b", _params, socket), do: {:noreply, socket}
    """

    (callbacks <> functions(2)) |> run() |> refute_issues()

    # The annotation covers the callback alone, not what follows it.
    (callbacks <> functions(3)) |> run() |> assert_issue()
  end

  test "a delegated callback leaves the function after it counted" do
    delegate = "@impl Oban.Worker\ndefdelegate backoff(job), to: Tymeslot.Meetings.Job\n"

    (delegate <> functions(2)) |> run() |> refute_issues()
    (delegate <> functions(3)) |> run() |> assert_issue()
  end

  test "a nested module is counted by itself" do
    nested = "defmodule Nested do\n#{functions(2)}\nend\n"

    (nested <> functions(2)) |> run() |> refute_issues()
  end

  test "functions defined in a module-level block count" do
    "if true do\n#{functions(3)}\nend" |> run() |> assert_issue()
  end

  test "a file listed in allowed_files is not flagged" do
    functions(3) |> run(allowed_files: ["tymeslot/meetings.ex"]) |> refute_issues()
    functions(3) |> run(allowed_files: ["tymeslot/polls.ex"]) |> assert_issue()
  end
end
