defmodule Tymeslot.Precommit.Suite do
  @moduledoc """
  Runs the Elixir suite for `Tymeslot.Precommit.Runner`, whole or split into
  partitions, and collects what the summary says about the run besides its
  result.

  ## Partitions

  Given a plan (see `Tymeslot.Precommit.CpuBudget`), the suite runs as that
  many `mix test` processes at once, each with its scheduler count appended to
  `ERL_FLAGS`. Which files each partition runs is chosen by recorded file
  durations where there are any, and by `mix test --partitions` otherwise (see
  `Tymeslot.Precommit.TestDurations`); a failed partition given its own files
  keeps them for running again.

  Each partition gets its own database and upload directory through
  `MIX_TEST_PARTITION`, set to the bare partition number whether Mix deals the
  partition's files or the partition is given its own, since `mix test
  --partitions` requires that form. A worktree already uses that
  variable as its database suffix, so the incoming value is passed on as
  `MIX_TEST_PARTITION_BASE` and the test config joins the two: partition 3 in a
  worktree suffixed `_next` uses `tymeslot_test_next3`. The databases are
  created and migrated by the `test` alias on first use.

  A partitioned run therefore never touches the unnumbered test database, which
  is what lets another repository's suite use that one at the same time. Each
  partition also records its failed tests in a manifest of its own; see
  `Tymeslot.Precommit.FailedTests`.

  ## What the summary is told

  Whether the run was CPU-throttled (`Tymeslot.Precommit.Throttle`), and, once
  every other step has finished, how the failed tests of a failed partitioned
  run fare rerun alone (`diagnose/2`). Neither changes the step's result.
  """

  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Precommit.CpuBudget
  alias Tymeslot.Precommit.FailedTests
  alias Tymeslot.Precommit.FlakyTests
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.Precommit.TestDurations
  alias Tymeslot.Precommit.Throttle

  @type outcome :: %{
          command: String.t(),
          tag_filters: [String.t()],
          env: atom(),
          output: String.t(),
          code: non_neg_integer(),
          notes: [String.t()],
          failures: FailedTests.failures() | nil,
          failed_files: [String.t()] | :unknown,
          partitions: %{FailedTests.test_id() => pos_integer()}
        }

  @doc """
  Runs the suite step `args` under `plan` (`nil` runs it whole).

  Options: `:capture` runs a mix command (`Tymeslot.Precommit.Runner.capture/3`),
  `:failures_manifest` is the manifest `mix test --failed` reads,
  `:cpu_sample` samples the CPU quota (`Tymeslot.Precommit.Throttle.sample/0`),
  and `:durations_dir` is where the suite's file durations are kept (see
  `Tymeslot.Precommit.TestDurations`).
  `diagnose/2` also reads `:rerun_switch`, the value of
  `PRECOMMIT_RERUN_FAILED`, and `:flaky_ledger`, the file that
  `Tymeslot.Precommit.FlakyTests` keeps (left out, nothing is kept).
  """
  @spec run([String.t()], atom(), CpuBudget.plan() | nil, keyword()) ::
          outcome()
  def run([command | _rest] = args, env, plan, opts) do
    sample = Keyword.fetch!(opts, :cpu_sample)
    before = sample.()
    {output, code, failed} = capture(args, env, plan, opts)

    %{
      command: command,
      tag_filters: tag_filters(args),
      env: env,
      output: output,
      code: code,
      notes: List.wrap(Throttle.note(before, sample.())),
      failures: failed.failures,
      failed_files: failed.files,
      partitions: failed.partitions
    }
  end

  @doc """
  The summary's lines on a finished run, and the output of the rerun they come
  from (empty when nothing was rerun). Only a failed partitioned run has its
  failed tests rerun alone: a whole run already had the gate's schedulers. The
  rerun only informs the summary, so an error raised while running it becomes a
  line of its own rather than ending the gate before the summary.
  """
  @spec diagnose(outcome(), keyword()) :: {[String.t()], String.t()}
  def diagnose(%{code: code, failures: failures} = outcome, opts)
      when code != 0 and failures != nil do
    {lines, output} =
      try do
        FailedTests.rerun(failures,
          capture: Keyword.fetch!(opts, :capture),
          command: outcome.command,
          tag_filters: outcome.tag_filters,
          env: outcome.env,
          manifest: Keyword.fetch!(opts, :failures_manifest),
          partition_base: System.get_env("MIX_TEST_PARTITION", ""),
          erl_flags: Runner.erl_flags(System.schedulers_online()),
          switch: Keyword.get(opts, :rerun_switch),
          on_passed_alone:
            &FlakyTests.record(&1, outcome.partitions, Keyword.get(opts, :flaky_ledger))
        )
      rescue
        exception ->
          {[
             "failed tests rerun alone: the rerun raised #{Exception.format_banner(:error, exception)}"
           ], ""}
      end

    {outcome.notes ++ lines, output}
  end

  def diagnose(outcome, _opts), do: {outcome.notes, ""}

  # The step's tag selection (`--include migrations` and the like), which the
  # rerun needs too: `--failed` alone leaves a failed test in an excluded
  # suite unrun.
  @tag_flags ~w(--include --exclude --only)

  defp tag_filters([flag, value | rest]) when flag in @tag_flags,
    do: [flag, value | tag_filters(rest)]

  defp tag_filters([_arg | rest]), do: tag_filters(rest)
  defp tag_filters([]), do: []

  defp capture(args, env, nil, opts) do
    {output, code} = Keyword.fetch!(opts, :capture).(args, env, [])
    {output, code, %{failures: nil, files: :unknown, partitions: %{}}}
  end

  defp capture(args, env, %{partitions: count} = plan, opts) do
    manifest = Keyword.fetch!(opts, :failures_manifest)
    dir = Keyword.fetch!(opts, :durations_dir)
    partitions = TestDurations.partition_args(args, count, dir)
    count = length(partitions)
    FailedTests.reset(manifest, count)

    run = %{
      capture: Keyword.fetch!(opts, :capture),
      env: env,
      plan: plan,
      manifest: manifest,
      dir: dir,
      base: System.get_env("MIX_TEST_PARTITION", "")
    }

    {output, code, exit_codes} =
      partitions
      |> Enum.with_index(1)
      |> Tasks.async_stream(&run_partition(&1, run), max_concurrency: count, timeout: :infinity)
      |> Enum.map(fn {:ok, result} -> result end)
      |> merge_partitions(count)

    TestDurations.record(count, dir)

    {output, code,
     %{
       failures: FailedTests.gather(manifest, exit_codes),
       files: FailedTests.failed_files(manifest, exit_codes),
       partitions: FailedTests.partitions(manifest, count)
     }}
  end

  defp run_partition({{partition_args, durations_env}, index}, run) do
    {output, code} =
      run.capture.(
        partition_args,
        run.env,
        [
          {"MIX_TEST_PARTITION", Integer.to_string(index)},
          {"MIX_TEST_PARTITION_BASE", run.base},
          {"ERL_FLAGS", Runner.erl_flags(CpuBudget.schedulers(run.plan, index))},
          {FailedTests.manifest_env(), FailedTests.partition_manifest(run.manifest, index)}
        ] ++ durations_env
      )

    {[output, TestDurations.rerun_hint(partition_args, code, index, run.dir)], code}
  end

  # The run's code is the first partition's non-zero one; the exit codes stay
  # in partition order for `FailedTests.gather/2`.
  defp merge_partitions(results, count) do
    outputs =
      results
      |> Enum.with_index(1)
      |> Enum.map(fn {{output, _code}, index} ->
        ["\n--- partition #{index} of #{count} ---\n", output]
      end)

    codes = Enum.map(results, &elem(&1, 1))
    {IO.iodata_to_binary(outputs), Enum.find(codes, 0, &(&1 != 0)), codes}
  end
end
