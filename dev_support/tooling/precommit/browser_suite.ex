defmodule Tymeslot.Precommit.BrowserSuite do
  @workflow ".github/workflows/e2e.yml"

  @moduledoc """
  Tells the reader of a narrowed gate that the browser suite (`mix test.e2e`)
  was not run, when the diff touches what only a browser sees break.

  The suite is no step of the gate: it is slow, and needs a browser and built
  assets. Its workflow runs it nightly and on pull requests touching certain
  paths, so a change that reaches main by a push is not covered before then
  unless somebody runs the suite by hand. Which paths those are is read from
  the workflow (`#{@workflow}`) each time, so there is no second list to keep.
  """

  # The list under `pull_request: paths:`, up to the first line that is not an
  # item of it.
  @filter ~r/^  pull_request:\n    paths:\n((?:      - "[^"\n]+"\n)+)/m
  @item ~r/- "([^"]+)"/

  @doc """
  The gate's `:skipped` entries for `changed`: the browser suite, or nothing
  when no changed path is one its workflow runs for.
  """
  @spec not_run([String.t()]) :: [{name :: String.t(), reason :: String.t()}]
  def not_run(changed) do
    patterns = @workflow |> File.read!() |> paths()

    case Enum.count(changed, fn path -> Enum.any?(patterns, &matches?(&1, path)) end) do
      0 -> []
      1 -> [{"e2e", "a changed file reaches the browser; run `mix test.e2e`"}]
      count -> [{"e2e", "#{count} changed files reach the browser; run `mix test.e2e`"}]
    end
  end

  @doc "The path patterns `workflow` runs pull requests for."
  @spec paths(String.t()) :: [String.t()]
  def paths(workflow) do
    case Regex.run(@filter, workflow) do
      [_filter, items] -> @item |> Regex.scan(items) |> Enum.map(&List.last/1)
      nil -> raise "no `pull_request: paths:` list found in #{@workflow}"
    end
  end

  # The two forms the workflow uses, of all that GitHub allows: everything
  # below a directory, and a single file.
  defp matches?(pattern, path) do
    case String.split(pattern, "/**") do
      [directory, ""] -> String.starts_with?(path, directory <> "/")
      [file] -> path == file
    end
  end
end
