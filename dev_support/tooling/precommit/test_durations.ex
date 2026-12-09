defmodule Tymeslot.Precommit.TestDurations do
  @moduledoc """
  Splits the gate's partitioned suite by how long each test file takes, rather
  than by file count.

  `mix test --partitions N` deals the files out in turn, in sorted path order,
  and ignores how long each one runs. Files range from milliseconds to tens of
  seconds, so one partition reliably ends up with more than its share and the
  rest sit idle while it finishes: measured on Core with six partitions, they
  finished between 163s and 210s, the same one last every time. The suite takes
  as long as its slowest partition.

  So every partitioned run records how long each file took (see
  `Tymeslot.Precommit.TestDurations.Formatter`), and the next run hands each
  partition an explicit list of files chosen to even out the totals, instead of
  `--partitions`. Durations are kept per checkout in `_build/test_durations.json`
  and merged after each run, so a narrowed `--affected` run updates the files it
  ran without forgetting the rest.

  ## Balancing

  A partition runs its async modules first, several at a time, then its sync
  modules one by one, so its wall clock is roughly its async phase plus the sum
  of its sync modules. The two phases are balanced separately: sync files by
  module wall time, async files by the sum of their tests' own times (their
  wall time overlaps with whatever ran beside them, which says little about the
  file). Each phase is split longest first, each file going to the partition
  with the least so far, and the partition with the most sync time is then
  paired with the one with the least async time. A file with no recorded time,
  such as a new test, counts as a sync file of median length.

  Without any durations yet, or when the suite's files cannot be named from its
  arguments, the run falls back to `--partitions` and records durations for the
  next one.

  ## Running a failed partition again

  The split follows durations that each run then updates, so the next run may
  divide the files differently, and a failure that depends on what else ran in
  its partition would not come back. A failed partition that was given its own
  files therefore keeps its arguments in `_build/test_partition.<n>.args` and
  says how to run them again (see `rerun_hint/4`).
  """

  alias Mix.Project
  alias Tymeslot.Precommit.TestDurations.Formatter

  @store "_build/test_durations.json"
  # Mix's defaults for which files under the test paths are suites. Neither
  # repository overrides them; the project's own values are honoured if set.
  @default_pattern "*.{ex,exs}"
  @default_load_filters [&__MODULE__.test_file?/1]
  # The `mix test` switches the gate's suite steps use. Any other switch makes
  # the positional arguments ambiguous, and the run falls back to
  # `--partitions`.
  @switches [
    warnings_as_errors: :boolean,
    color: :boolean,
    preload_modules: :boolean,
    include: :keep,
    exclude: :keep,
    only: :keep
  ]

  @type duration :: %{seconds: float(), async: boolean()}

  @doc """
  The argument list and extra environment for each of `count` partitions of the
  suite run as `args`.

  Each partition records its durations to a file of its own, which `record/1`
  merges once all of them have finished.
  """
  @spec partition_args([String.t()], pos_integer(), String.t()) :: [
          {[String.t()], [{String.t(), String.t()}]}
        ]
  def partition_args(args, count, dir \\ File.cwd!()) do
    formatter = formatter_args()

    groups =
      with durations when durations != %{} <- load(dir),
           {:ok, base, files} <- suite_files(args, dir) do
        files
        |> split(count, durations)
        |> Enum.map(&(base ++ formatter ++ &1))
      else
        _no_durations_or_files -> []
      end

    groups =
      if groups == [],
        do:
          List.duplicate(args ++ formatter ++ ["--partitions", Integer.to_string(count)], count),
        else: groups

    groups
    |> Enum.with_index(1)
    |> Enum.map(fn {group_args, index} ->
      {group_args, [{Formatter.env_var(), partition_file(dir, index)}]}
    end)
  end

  @doc """
  Merges what the `count` partitions recorded into the store, then removes
  their files. A file not run this time keeps its previous duration.
  """
  @spec record(pos_integer(), String.t()) :: :ok
  def record(count, dir \\ File.cwd!()) do
    files = Enum.map(1..count, &partition_file(dir, &1))
    recorded = files |> Enum.map(&read/1) |> Enum.reduce(%{}, &Map.merge(&2, &1))

    if recorded != %{} do
      path = Path.join(dir, @store)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(Map.merge(read(path), recorded)))
    end

    Enum.each(files, &File.rm/1)
  end

  @doc """
  What partition `index` adds to its output once it has finished with exit
  status `code`: nothing if it passed or if Mix dealt its files, otherwise
  where its arguments are now kept and the command that runs them again.
  """
  @spec rerun_hint([String.t()], non_neg_integer(), pos_integer(), String.t()) :: String.t()
  def rerun_hint(_args, 0, _index, _dir), do: ""

  def rerun_hint(args, _code, index, dir) do
    if "--partitions" in args do
      ""
    else
      kept = "_build/test_partition.#{index}.args"
      File.mkdir_p!(Path.join(dir, "_build"))
      File.write!(Path.join(dir, kept), Enum.join(args -- formatter_args(), " ") <> "\n")

      "\nThis partition's files are in #{kept}. Run them again, with the seed " <>
        "printed above, as: mix $(cat #{kept}) --seed <seed>\n"
    end
  end

  @doc """
  Splits `files` into at most `count` lists of roughly equal running time.
  `durations` maps a file to its record; see *Balancing* in the moduledoc.
  """
  @spec split([String.t()], pos_integer(), %{String.t() => duration()}) :: [[String.t()]]
  def split(files, count, durations) do
    {async, sync} = Enum.split_with(files, &match?(%{async: true}, durations[&1]))
    fallback = median(for {_file, %{async: false, seconds: s}} <- durations, do: s)
    cost = fn file -> durations |> Map.get(file, %{seconds: fallback}) |> Map.fetch!(:seconds) end

    sync_bins = sync |> pack(count, cost) |> Enum.sort_by(&elem(&1, 0), :desc)
    async_bins = async |> pack(count, cost) |> Enum.sort_by(&elem(&1, 0), :asc)

    sync_bins
    |> Enum.zip_with(async_bins, fn {_s, sync_files}, {_a, async_files} ->
      Enum.sort(sync_files ++ async_files)
    end)
    |> Enum.reject(&(&1 == []))
  end

  @doc false
  @spec test_file?(String.t()) :: boolean()
  def test_file?(path), do: String.ends_with?(path, "_test.exs")

  # Longest first, each to the bin with the least so far. Returns `count`
  # `{total, files}` bins, some possibly empty.
  defp pack(files, count, cost) do
    bins = List.duplicate({0.0, []}, count)

    files
    |> Enum.sort_by(&{-cost.(&1), &1})
    |> Enum.reduce(bins, fn file, bins ->
      [{total, members} | rest] = Enum.sort_by(bins, &elem(&1, 0))
      [{total + cost.(file), [file | members]} | rest]
    end)
  end

  defp median([]), do: 1.0

  defp median(values) do
    sorted = Enum.sort(values)
    Enum.at(sorted, div(length(sorted), 2))
  end

  # The step's own arguments and the test files it runs: the paths it names, or
  # every suite under the project's test paths when it names none.
  defp suite_files([task | rest], dir) do
    case OptionParser.parse(rest, strict: @switches) do
      {_opts, positional, []} ->
        base = [task | rest -- positional]
        paths = if positional == [], do: test_paths(), else: positional
        {:ok, base, paths |> Enum.flat_map(&expand(&1, dir)) |> Enum.uniq()}

      {_opts, _positional, _invalid} ->
        :error
    end
  end

  defp test_paths, do: Project.config()[:test_paths] || ["test"]

  # Mirrors how `mix test` reads a path: a file is run as named, a directory
  # contributes the files under it that pass the project's load filters and
  # none of its ignore filters.
  defp expand(path, dir) do
    full = Path.expand(path, dir)

    cond do
      File.regular?(full) ->
        [path]

      File.dir?(full) ->
        config = Project.config()
        pattern = config[:test_pattern] || @default_pattern
        load = config[:test_load_filters] || @default_load_filters
        ignore = config[:test_ignore_filters] || []

        dir
        |> Path.join(Path.join(path, "**/#{pattern}"))
        |> Path.wildcard()
        |> Enum.map(&Path.relative_to(&1, dir))
        |> Enum.filter(&(matches?(&1, load) and not matches?(&1, ignore)))

      true ->
        []
    end
  end

  defp matches?(path, filters) do
    Enum.any?(filters, fn
      fun when is_function(fun, 1) -> fun.(path)
      %Regex{} = regex -> Regex.match?(regex, path)
      file when is_binary(file) -> file == path
    end)
  end

  defp load(dir) do
    for {file, %{"seconds" => seconds, "async" => async}} <- read(Path.join(dir, @store)),
        into: %{},
        do: {file, %{seconds: seconds, async: async}}
  end

  defp read(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{} = map} <- JSON.decode(contents) do
      map
    else
      _missing_or_corrupt -> %{}
    end
  end

  # The gate's own formatter, plus ExUnit's, which naming any formatter drops.
  defp formatter_args,
    do: ["--formatter", inspect(Formatter), "--formatter", "ExUnit.CLIFormatter"]

  defp partition_file(dir, index), do: Path.join(dir, "_build/test_durations.#{index}.json")
end
