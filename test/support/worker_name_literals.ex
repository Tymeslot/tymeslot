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

  # Read from the beam file rather than the loaded module: loading every
  # module of both apps is what makes the check slow under load.
  defp oban_worker?(module) do
    with path when is_list(path) <- :code.which(module),
         {:ok, {^module, [attributes: attributes]}} <- :beam_lib.chunks(path, [:attributes]) do
      Worker in List.flatten(Keyword.get_values(attributes, :behaviour))
    else
      _not_found -> false
    end
  end
end
