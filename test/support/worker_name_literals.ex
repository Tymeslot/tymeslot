defmodule Tymeslot.Test.WorkerNameLiterals do
  @moduledoc """
  Finds Oban worker names written out as strings in source files.

  A query that finds a worker's jobs by its name typed out as a string keeps
  compiling after the worker is renamed or moved, and then silently matches
  nothing. Code takes the worker module and turns it into Oban's name with
  `Oban.Worker.to_string/1` instead; each repo's test holds its `lib/` to
  that with `quoted/2`.
  """

  alias Oban.Worker

  @doc "The name Oban stores for every worker module of `apps`."
  @spec worker_names([atom()]) :: [String.t()]
  def worker_names(apps) do
    for app <- apps,
        {:ok, modules} = :application.get_key(app, :modules),
        module <- modules,
        oban_worker?(module),
        do: Worker.to_string(module)
  end

  @doc "`{file, name}` for every one of `names` quoted in a file matching `glob`."
  @spec quoted(String.t(), [String.t()]) :: [{String.t(), String.t()}]
  def quoted(glob, names) do
    for file <- Path.wildcard(glob),
        source = File.read!(file),
        name <- names,
        String.contains?(source, ~s("#{name}")) or
          String.contains?(source, ~s("Elixir.#{name}")),
        do: {file, name}
  end

  defp oban_worker?(module) do
    Code.ensure_loaded?(module) and
      Worker in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))
  end
end
