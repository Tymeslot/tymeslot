defmodule Tymeslot.Precommit.FailedTests do
  @max_rerun 20
  @rerun_switch "PRECOMMIT_RERUN_FAILED"
  @rerun_timeout_minutes 10

  @moduledoc """
  The failed tests of a partitioned suite: where each partition records them,
  how they are gathered for `mix test --failed`, and the diagnostic rerun that
  tells a load failure from a real one.

  ## One failures manifest per partition

  ExUnit records failed tests in a manifest that it reads when a run starts and
  rewrites when it finishes, which is what `mix test --failed` reads. Partitions
  running side by side on one shared manifest would each overwrite the others',
  leaving only the last partition's failures behind. So each partition is given
  a manifest of its own through `MIX_TEST_FAILURES_MANIFEST` (which
  `config/test.exs` passes to ExUnit's `:failures_manifest_path`), emptied
  before the suite starts, and once every partition has finished their
  failures are written together to the manifest a plain `mix test --failed`
  reads. After a partitioned gate, that reruns exactly the gate's failures.

  ## Rerunning the failures alone

  A partition runs on one scheduler or two, beside the other partitions and
  the static checks, and a test with a tight time bound can fail there only
  because the CPU was not its own. So when the suite fails, its failed tests
  are run once more, unpartitioned, in a single VM with every scheduler the
  gate had, and each is reported as having passed or failed alone. A test that
  passes alone is likely load-sensitive; one that fails again is likely a real
  failure. Either way the suite stays failed: the rerun is evidence for the
  reader, never a retry that could turn a failure into a pass. Those that
  passed alone are also kept in a ledger, `Tymeslot.Precommit.FlakyTests`.

  The rerun is skipped when more than #{@max_rerun} tests failed, since that many
  failures at once point at something broken rather than at load, and when
  `#{@rerun_switch}=0` turns it off. It reuses the first partition's
  database, which is free once the partitions have finished, and a manifest of
  its own, so that what it records does not replace the gate's. A rerun still
  running after #{@rerun_timeout_minutes} minutes is abandoned, so that a hung
  test cannot hold back a summary whose result is already known.
  """

  @manifest_env "MIX_TEST_FAILURES_MANIFEST"
  # Kept equal to the default `:failures_manifest_path` in `config/test.exs`.
  @default_manifest "_build/test/.mix_test_failures"
  @manifest_vsn 1
  # What `mix test` exits with when tests failed and nothing else did.
  @tests_failed 2

  @type test_id :: {module(), atom()}
  @type failures :: %{test_id() => Path.t()} | :all

  @doc "The manifest a plain `mix test --failed` reads, from the project root."
  @spec default_manifest() :: Path.t()
  def default_manifest, do: Path.expand(@default_manifest)

  @doc "The environment variable that turns the rerun off when set to `0`."
  @spec rerun_switch() :: String.t()
  def rerun_switch, do: @rerun_switch

  @doc "The environment variable that names a run's manifest."
  @spec manifest_env() :: String.t()
  def manifest_env, do: @manifest_env

  @doc "The manifest partition `index` writes to."
  @spec partition_manifest(Path.t(), pos_integer()) :: Path.t()
  def partition_manifest(manifest, index), do: "#{manifest}.partition#{index}"

  @doc """
  Removes what earlier runs left in the partitions' manifests, so that each
  holds only this run's failures once it finishes.
  """
  @spec reset(Path.t(), pos_integer()) :: :ok
  def reset(manifest, count) do
    Enum.each(1..count, &File.rm(partition_manifest(manifest, &1)))
  end

  @doc """
  Gathers the partitions' failures and writes them to `manifest`, given each
  partition's exit code in partition order. A partition that recorded `:all`
  (its suite stopped before its tests finished) makes the whole result `:all`,
  which `mix test --failed` reads as "run everything". So does a partition that
  failed without writing a manifest at all: ExUnit writes it only once the suite
  has run, so the partition died first (killed, or its database setup failed)
  and which of its tests would have failed is unknown. A partition that passed
  without a manifest ran no tests and contributes nothing.
  """
  @spec gather(Path.t(), [non_neg_integer()]) :: failures()
  def gather(manifest, exit_codes) do
    failures =
      exit_codes
      |> Enum.with_index(1)
      |> Enum.map(fn {code, index} ->
        read_partition(partition_manifest(manifest, index), code)
      end)
      |> Enum.reduce(%{}, fn
        :all, _acc -> :all
        _partition, :all -> :all
        partition, acc -> Map.merge(acc, partition)
      end)

    write!(manifest, failures)
    failures
  end

  @doc """
  The test files with a failed test, relative to the current directory, given
  each partition's exit code in partition order; `:unknown` when running them
  again would not be enough to clear the suite's failure. That is so when a
  partition failed for any reason beyond its tests: it died, it stopped early,
  or `--warnings-as-errors` found a warning, which `mix test` reports through an
  exit code of its own. A failed test defined outside the test files, by a
  shared case template, cannot be run again by its path either.
  """
  @spec failed_files(Path.t(), [non_neg_integer()]) :: [String.t()] | :unknown
  def failed_files(manifest, exit_codes) do
    files =
      for {code, index} <- Enum.with_index(exit_codes, 1), code != 0 do
        with @tests_failed <- code,
             failures when is_map(failures) and failures != %{} <-
               read_partition(partition_manifest(manifest, index), code) do
          failures |> Map.values() |> Enum.map(&Path.relative_to_cwd/1)
        else
          _other_reason -> [:unknown]
        end
      end

    files = files |> List.flatten() |> Enum.uniq()

    if files != [] and Enum.all?(files, &test_file?/1), do: Enum.sort(files), else: :unknown
  end

  defp test_file?(:unknown), do: false

  defp test_file?(path),
    do: Path.type(path) == :relative and String.ends_with?(path, "_test.exs")

  @doc """
  The partition each failed test failed in, given how many partitions wrote a
  manifest.
  """
  @spec partitions(Path.t(), pos_integer()) :: %{test_id() => pos_integer()}
  def partitions(manifest, count) do
    for index <- 1..count,
        failures = read(partition_manifest(manifest, index)),
        is_map(failures),
        {id, _file} <- failures,
        into: %{},
        do: {id, index}
  end

  @doc """
  Reruns `failures` alone and returns the summary's lines about them along with
  the rerun's output (empty when it did not run). `capture` runs a mix command
  as `Tymeslot.Precommit.Runner.capture/3` does; `command` and `tag_filters`
  (`--include migrations` and the like) are the step's own, so the rerun
  selects the suites the step did; `switch` is the value of
  `#{@rerun_switch}`, read by the caller; `timeout` replaces the
  #{@rerun_timeout_minutes}-minute bound, in milliseconds. `on_passed_alone`
  is given each test that passed alone with its file, and returns lines to add
  to the summary's.
  """
  @spec rerun(failures(), keyword()) :: {[String.t()], String.t()}
  def rerun(failures, opts) do
    case skip_reason(failures, Keyword.get(opts, :switch)) do
      nil -> run_alone(failures, opts)
      reason -> {["failed tests not rerun alone: #{reason}"], ""}
    end
  end

  @doc false
  @spec skip_reason(failures(), String.t() | nil) :: String.t() | nil
  def skip_reason(_failures, switch) when switch in ["0", "false"],
    do: "#{@rerun_switch}=#{switch}"

  def skip_reason(:all, _switch),
    do: "a partition stopped before its tests finished, so which tests failed is unknown"

  def skip_reason(failures, _switch) when map_size(failures) == 0,
    do: "no test failed; the step failed outside the tests"

  def skip_reason(failures, _switch) when map_size(failures) > @max_rerun,
    do: "#{map_size(failures)} tests failed, more than load explains (at most #{@max_rerun})"

  def skip_reason(_failures, _switch), do: nil

  defp run_alone(failures, opts) do
    manifest = Keyword.fetch!(opts, :manifest) <> ".rerun"
    write!(manifest, failures)

    capture = fn ->
      Keyword.fetch!(opts, :capture).(
        [Keyword.fetch!(opts, :command) | Keyword.get(opts, :tag_filters, [])] ++ ["--failed"],
        Keyword.fetch!(opts, :env),
        [
          {@manifest_env, manifest},
          {"MIX_TEST_PARTITION", "1"},
          {"MIX_TEST_PARTITION_BASE", Keyword.fetch!(opts, :partition_base)},
          {"ERL_FLAGS", Keyword.fetch!(opts, :erl_flags)}
        ]
      )
    end

    timeout = Keyword.get(opts, :timeout, :timer.minutes(@rerun_timeout_minutes))

    case bounded(capture, timeout) do
      {:ok, {output, code}} ->
        after_rerun = read(manifest)
        lines = verdicts(failures, after_rerun, output, code)
        {lines ++ report_passed_alone(failures, after_rerun, output, opts), output}

      :timeout ->
        {["failed tests rerun alone: the rerun did not finish within #{format_ms(timeout)}"], ""}
    end
  end

  defp report_passed_alone(failures, after_rerun, output, opts) do
    on_passed_alone = Keyword.get(opts, :on_passed_alone, fn _tests -> [] end)

    if completed?(after_rerun, output),
      do: failures |> Map.drop(Map.keys(after_rerun)) |> Enum.sort() |> on_passed_alone.(),
      else: []
  end

  # Killing the task closes the port to `mix test`, which the rerun's own
  # per-test timeouts then bring to an end; the gate does not wait for that.
  # An error in the task is raised again here rather than crashing the caller
  # through the link, so the caller can rescue it.
  defp bounded(fun, timeout) do
    task =
      Task.async(fn ->
        try do
          {:returned, fun.()}
        rescue
          exception -> {:raised, exception, __STACKTRACE__}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:returned, result}} -> {:ok, result}
      {:ok, {:raised, exception, stacktrace}} -> reraise exception, stacktrace
      nil -> :timeout
    end
  end

  defp format_ms(ms) when rem(ms, 60_000) == 0, do: "#{div(ms, 60_000)} minutes"
  defp format_ms(ms), do: "#{ms} ms"

  @doc false
  @spec verdicts(failures(), failures(), String.t(), non_neg_integer()) :: [String.t()]
  def verdicts(failures, after_rerun, output, code) do
    if completed?(after_rerun, output) do
      header = "failed tests rerun alone, unpartitioned (the suite stays failed):"

      lines =
        failures
        |> Enum.sort_by(fn {{module, name}, _file} -> {inspect(module), name} end)
        |> Enum.map(fn {{module, name} = id, _file} ->
          verdict =
            if Map.has_key?(after_rerun, id),
              do: "failed alone",
              else: "passed alone: likely load-sensitive"

          "  #{name} (#{inspect(module)}): #{verdict}"
        end)

      [header | lines]
    else
      [
        "failed tests rerun alone: the rerun did not complete (exit #{code}); its output follows the suite's"
      ]
    end
  end

  # ExUnit prints its tally only once the suite has run, so a rerun that died
  # first (a database it could not reach, a crash in the test helper) leaves the
  # manifest as it was written and would otherwise read as every test failing.
  # The tally reads `Result: 1/2 passed` (or `Result: 2 passed`); older ExUnit
  # printed `2 tests, 1 failure`.
  @tally ~r/^Result: \d+(\/\d+)? passed|\d+ tests?, \d+ failures?/m

  defp completed?(:all, _output), do: false
  defp completed?(_failures, output), do: output =~ @tally

  defp read_partition(path, code) do
    if code != 0 and not File.exists?(path), do: :all, else: read(path)
  end

  # The manifest's format is ExUnit's own: `{version, failures}` as an Erlang
  # term. A version this module does not know reads as no failures, which is
  # also what ExUnit does with one it does not know.
  defp read(path) do
    with {:ok, binary} <- File.read(path),
         {@manifest_vsn, failures} when is_map(failures) or failures == :all <-
           safe_binary_to_term(binary) do
      failures
    else
      _unreadable -> %{}
    end
  end

  defp write!(path, failures) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary({@manifest_vsn, failures}))
  end

  defp safe_binary_to_term(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> :error
  end
end
