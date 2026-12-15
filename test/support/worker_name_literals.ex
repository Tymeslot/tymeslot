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
    apps
    |> Enum.flat_map(fn app ->
      {:ok, modules} = :application.get_key(app, :modules)
      ebin = Application.app_dir(app, "ebin")
      Enum.map(modules, &{&1, Path.join(ebin, "#{&1}.beam")})
    end)
    |> Task.async_stream(fn {module, path} -> {module, oban_worker?(module, path)} end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, {module, worker?}} ->
      if worker?, do: [Worker.to_string(module)], else: []
    end)
    |> Enum.sort()
  end

  @doc "`{file, name}` for every one of `names` quoted in a file matching `glob`."
  @spec quoted(String.t(), [String.t()]) :: [{String.t(), String.t()}]
  def quoted(_glob, []), do: []

  def quoted(glob, names) do
    by_literal =
      for name <- names,
          literal <- [~s("#{name}"), ~s("Elixir.#{name}")],
          into: %{},
          do: {literal, name}

    pattern = :binary.compile_pattern(Map.keys(by_literal))

    for file <- Path.wildcard(glob),
        name <- file |> File.read!() |> literals(pattern, by_literal),
        do: {file, name}
  end

  defp literals(source, pattern, by_literal) do
    source
    |> :binary.matches(pattern)
    |> Enum.map(fn {start, length} ->
      Map.fetch!(by_literal, binary_part(source, start, length))
    end)
    |> Enum.uniq()
  end

  # Read from the beam file in the app's ebin rather than the loaded module,
  # and find the file from the app rather than with `:code.which/1`: loading
  # a module and searching the code path both go through the one code server,
  # which every other test loading modules is queuing on under a busy gate.
  # The caller reads the files in parallel to hide the I/O latency.
  defp oban_worker?(module, path) do
    case :beam_lib.chunks(String.to_charlist(path), [:attributes]) do
      {:ok, {^module, [attributes: attributes]}} ->
        Worker in List.flatten(Keyword.get_values(attributes, :behaviour))

      _not_found ->
        false
    end
  end
end
