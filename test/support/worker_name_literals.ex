defmodule Tymeslot.Test.WorkerNameLiterals do
  @moduledoc """
  Finds Oban worker names written out as strings in source files.

  A query that finds a worker's jobs by its name typed out as a string keeps
  compiling after the worker is renamed or moved, and then silently matches
  nothing. Code takes the worker module and turns it into Oban's name with
  `Oban.Worker.to_string/1` instead; each repo's test holds its `lib/` to
  that with `quoted/1`.
  """

  alias Oban.Worker

  @quoted_module ~S/"(Elixir\.)?[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)+"/

  @doc """
  `{file, name}` for every Oban worker quoted in a file under `dir`.

  One `grep` collects the quoted module names, and only those few are checked
  for being workers. Reading each source file from here instead costs a
  process round trip per file, and on a busy gate every round trip waits for
  the other running tests, which adds up to more than a test's timeout.
  """
  @spec quoted(Path.t()) :: [{Path.t(), String.t()}]
  def quoted(dir) do
    dir
    |> quoted_modules()
    |> Enum.filter(fn {_file, name} -> oban_worker?(name) end)
  end

  defp quoted_modules(dir) do
    case System.cmd("grep", ["-roE", @quoted_module, dir], env: []) do
      {output, 0} -> output |> String.split("\n", trim: true) |> Enum.map(&parse/1) |> Enum.uniq()
      {"", 1} -> []
    end
  end

  # grep prints `file:"Quoted.Name"`.
  defp parse(line) do
    [file, name, ""] = String.split(line, [":\"", "\""])
    {file, String.replace_prefix(name, "Elixir.", "")}
  end

  defp oban_worker?(name), do: match?({:ok, _module}, Worker.from_string(name))
end
