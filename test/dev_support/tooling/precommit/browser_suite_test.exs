defmodule Tymeslot.Precommit.BrowserSuiteTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support

  alias Tymeslot.Precommit.BrowserSuite

  @workflow ".github/workflows/e2e.yml"

  test "names the browser suite as not run for a path its workflow runs for" do
    for path <- [
          "assets/js/hooks/agenda.js",
          "lib/tymeslot_web/live/dashboard_live.ex",
          "test/support/browser_case.ex"
        ] do
      assert [{"e2e", reason}] = BrowserSuite.not_run(["README.md", path])
      assert reason == "a changed file reaches the browser; run `mix test.e2e`"
    end

    assert [{"e2e", "2 changed files reach" <> _rest}] =
             BrowserSuite.not_run(["mix.lock", "assets/css/app.css"])
  end

  test "says nothing when no changed path is among them" do
    assert BrowserSuite.not_run([]) == []

    # The last two share only the start of a listed path.
    assert BrowserSuite.not_run([
             "lib/tymeslot/bookings.ex",
             "lib/tymeslot_web/live_socket.ex",
             "config/test.exs.example"
           ]) == []
  end

  test "reads every path of the workflow's filter, each in a form it can match" do
    workflow = File.read!(@workflow)
    paths = BrowserSuite.paths(workflow)

    # Counted without the module's own reading of the file: the workflow's
    # quoted list items are its filter's and nobody else's.
    items = workflow |> String.split("\n") |> Enum.filter(&(String.trim(&1) =~ ~r/^- "/))

    assert length(items) > 5
    assert length(paths) == length(items)
    assert @workflow in paths

    unsupported = Enum.filter(paths, &(String.replace_suffix(&1, "/**", "") =~ ~r/[*?\[\]!]/))
    assert unsupported == []
  end

  test "refuses a workflow whose filter it cannot find" do
    assert_raise RuntimeError, ~r/no `pull_request: paths:` list/, fn ->
      BrowserSuite.paths("on:\n  push:\n    branches: [main]\n")
    end
  end
end
