defmodule Tymeslot.Precommit.Runner do
  @moduledoc """
  Shared engine behind `mix precommit` and `mix saas.precommit`.

  Runs a list of `{name, args, env}` steps, keeps going after a failure so a
  single run reports everything that needs fixing, and prints a summary,
  followed by the failures themselves (see `Tymeslot.Precommit.Failures`). The
  one exception is compilation: any step named "compile" (or a variant, such
  as a second compile in a different `MIX_ENV`) is a barrier: if it fails,
  downstream steps would only report noise, so the run stops there.

  A `mix compile` step also fails when it prints a warning located in a path
  dependency, even though it exits zero. `--warnings-as-errors` never reaches a
  dependency (`mix deps.compile` passes `--no-warnings-as-errors`), and a path
  dependency is source the workspace owns, so its warnings are defects too.
  Warnings in fetched packages still pass.

  ## What runs at the same time

  Once the compile barriers have passed, nothing downstream needs anything from
  another step beyond the build they established, so run in sequence the gate
  simply adds every step's wall clock together. Instead:

    * **The suite** starts in the background straight away. It is the long pole
      and the only step under `MIX_ENV=test`, so it takes a different build lock
      from everything else and never waits on it. Given a `:suite_plan`, it is
      also split into `mix test` runs of its own (see *Partitioning the
      suite*).
    * **Steps that write the dev build** (`gettext.check`, which recompiles when
      its inputs moved) run next, one at a time in the foreground, so nothing
      reads the build while it is being rewritten.
    * **Every other step** then runs concurrently. They only read the build, or
      reach it through `mix compile`, which Mix serialises behind its build lock
      and which is a no-op by this point. Each of these is mostly Mix boot time
      plus one tool, so the group finishes in about the time of its slowest
      member, credo or dialyzer, instead of their sum.

  Output from a concurrent step, the suite included, is buffered and printed
  whole the moment that step finishes, header and output in a single write, so
  two steps never interleave and a finished suite's failures are readable while
  dialyzer is still running. That is the cost of the arrangement: nothing
  scrolls live after the compile steps.

  ## Who yields under contention

  The suite is the step whose deadline is tight: ExUnit kills a test after 60
  seconds, and the partitions are sized as if the cores were theirs. Dialyzer,
  credo and sobelow have no deadline, but left at the same priority the kernel
  splits the cores evenly between them and the partitions, and a test that
  takes seconds alone has been seen to time out. So every step except the
  suite is started under `nice` (see `launcher/1`). On an idle machine that
  changes nothing; under load the steps that can wait do.

  The JavaScript suites are niced too, though vitest has a per-test deadline
  of its own: both repos' `assets/vitest.config.js` raise it to 30 seconds so
  that waiting for the CPU does not count as failing. Keep those limits in
  step with this arrangement; a new JavaScript suite with a timeout needs the
  same headroom.

  ## Step results as they happen

  Every step also prints one plain line the moment it finishes, before any
  buffered output that goes with it: `precommit: ok credo`, or `precommit:
  failed test (2)`. The suite's comes from its own task, so it is not held back
  until the static checks are done. The prefix is a contract: the workspace
  `mix.sh -p` buffers each repository's output until the whole run finishes, and
  forwards only these lines to the terminal as they arrive, so a run that is
  interrupted has still reported every step that finished.

  A concurrent step that passes but whose output carries warnings, today the
  modules over the soft limits of `CredoChecks.LargeModules` (length) and
  `CredoChecks.WideModules` (public functions), also prints
  `precommit: warn credo (2)`, and the warnings are listed again under the
  summary, so a green run cannot bury them in credo's block.

  `--fail-fast` turns all of this off and runs everything in sequence. It asks
  for the first failure as soon as possible, which is incompatible with steps
  whose results are only known when they finish together.

  ## Steps left out on purpose

  `mix precommit --affected` drops the steps a diff cannot reach (see
  `Tymeslot.Precommit.Affected`) and passes them as `:skipped`, each with its
  reason. The summary lists them after the steps that ran, so a narrowed run
  can never read as the full gate. `:details` says of a step that did run what it
  was narrowed to, by name, and is printed beside its result.

  The `:on_results` callback receives the results of every run, and for each
  failed suite its failed test files (`:unknown` when they do not account for the
  failure), which is how `Tymeslot.Precommit.PassRecord` learns of them.

  ## Partitioning the suite

  Most of the suite's wall clock is its synchronous modules, which ExUnit runs
  one at a time however many cores are free. Partitions are separate OS
  processes, so they run those modules side by side. The `:suite_plan` option
  is called when the suite starts and returns how many partitions to run and how
  many schedulers each may use (see `Tymeslot.Precommit.CpuBudget`), or `nil` to
  run it whole. `Tymeslot.Precommit.Suite` runs it either way, choosing which
  files each partition runs by recorded file durations where there are any
  (see `Tymeslot.Precommit.TestDurations`), and its notes (a CPU-throttled
  run, failed tests rerun alone) follow the summary without changing the
  result. `:rerun_switch` is the value of `PRECOMMIT_RERUN_FAILED`, which `mix
  precommit` reads; left out, the failed tests are rerun. `:flaky_ledger` is the
  file those that pass alone are recorded in (see
  `Tymeslot.Precommit.FlakyTests`); left out, they are not. `:failures_manifest`
  and `:cpu_sample` replace the manifest `mix test --failed` reads and the
  CPU-quota sampler, `:durations_dir` the directory the file durations are kept
  under, and `:suite_marker` the file that exists while the suite runs (see
  `admitted/4`), for tests.
  """

  alias Mix.Project
  alias Mix.SCM.Path, as: PathSCM
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Precommit.CpuBudget
  alias Tymeslot.Precommit.FailedTests
  alias Tymeslot.Precommit.Failures
  alias Tymeslot.Precommit.Suite
  alias Tymeslot.Precommit.Tee
  alias Tymeslot.Precommit.Throttle

  @barrier_prefix "compile"
  @result_prefix "precommit: "
  # The prefix `CredoChecks.LargeModules` and `CredoChecks.WideModules` start
  # a warning's message with.
  # The checks are not compiled into the build, so the literal is repeated here.
  @warning_marker "Soft limit:"
  @dialyzer_schedulers 8
  # Schedulers for a static check running beside the suite, dialyzer aside; see
  # `beside_suite_env/1`.
  @beside_suite_schedulers 2

  @type step :: {name :: String.t(), args :: [String.t()], env :: atom()}
  @type result :: {name :: String.t(), :passed | :failed | :skipped, non_neg_integer()}
  @type cmd_fun :: ([String.t()], atom() -> {String.t(), non_neg_integer()})
  @type capture_fun ::
          ([String.t()], atom(), [{String.t(), String.t()}] -> {String.t(), non_neg_integer()})
  @type suite_plan_fun :: (-> CpuBudget.plan() | nil)

  # `test.elixir` is the suite in the repository that consumes Core as a path
  # dependency, whose `test` alias also runs the JavaScript suites; its gate
  # runs those as a step of their own.
  @suite_commands ~w[test test.elixir]

  @doc """
  Whether `step` runs the Elixir suite.

  Keyed off the command rather than the step's display name, matching
  `step_env/1`: the name is a label and can be reworded, the command is the
  contract.
  """
  @spec suite?(step()) :: boolean()
  def suite?({_name, [command | _rest], _env}), do: command in @suite_commands

  @spec run([step()], boolean(), keyword()) :: :ok
  def run(steps, fail_fast?, opts \\ []) do
    cmd_fun = Keyword.get(opts, :cmd, &cmd/2)

    {finished, warnings, notes, failed_files} =
      run_all(steps, fail_fast?, cmd_fun, suite_options(opts))

    results = Enum.map(finished, fn {name, status, code, _output} -> {name, status, code} end)

    Keyword.get(opts, :on_results, fn _results, _failed_files -> :ok end).(results, failed_files)
    report(results, Keyword.get(opts, :details, %{}), Keyword.get(opts, :skipped, []), warnings)
    report_notes(notes)
    IO.write(Failures.block(failures(steps, finished), roots: source_roots(), notes: notes))

    if Enum.any?(results, &match?({_name, :failed, _code}, &1)) do
      exit({:shutdown, 1})
    end

    :ok
  end

  defp failures(steps, finished) do
    args = Map.new(steps, fn {name, args, _env} -> {name, args} end)
    for {name, :failed, code, output} <- finished, do: {name, args[name], code, output}
  end

  # The applications whose source this workspace owns: the project itself and
  # its path dependencies.
  defp source_roots do
    paths = Project.deps_paths()

    path_dependencies()
    |> Map.new(&{Atom.to_string(&1), Path.relative_to_cwd(paths[&1], force: true)})
    |> Map.put(Atom.to_string(Project.config()[:app]), ".")
  end

  defp suite_options(opts) do
    %{
      capture: Keyword.get(opts, :capture, &capture/3),
      plan: Keyword.get(opts, :suite_plan, fn -> nil end),
      failures_manifest:
        Keyword.get_lazy(opts, :failures_manifest, &FailedTests.default_manifest/0),
      cpu_sample: Keyword.get(opts, :cpu_sample, &Throttle.sample/0),
      rerun_switch: Keyword.get(opts, :rerun_switch),
      flaky_ledger: Keyword.get(opts, :flaky_ledger),
      # Where the suite's file durations are kept; see TestDurations.
      durations_dir: Keyword.get_lazy(opts, :durations_dir, &File.cwd!/0),
      marker: Keyword.get_lazy(opts, :suite_marker, &suite_marker/0)
    }
  end

  # `--fail-fast` keeps the plain sequential path: a run that stops at the first
  # failure cannot also be waiting on a step that only reports at the end.
  defp run_all(steps, true, cmd_fun, _suite),
    do: {run_steps(steps, true, cmd_fun, []), [], [], %{}}

  defp run_all(steps, false, cmd_fun, suite) do
    {head, tail} = split_after_last_barrier(steps)
    head_results = run_steps(head, false, cmd_fun, [])

    if broken?(head_results) do
      {head_results, [], [], %{}}
    else
      {backgrounded, tail} = Enum.split_with(tail, &background?/1)

      # Started here rather than at the top of the run because the suite needs
      # the beams the compile steps produce, and a build that does not compile
      # is the case those barriers exist to stop.
      tasks = Enum.map(backgrounded, &start_background(&1, suite))
      beside_suite? = backgrounded != []
      {tail_results, warnings} = run_tail(head, tail, cmd_fun, {suite.capture, beside_suite?})
      {suite_results, outcomes} = tasks |> Enum.map(&join/1) |> Enum.unzip()

      # Only now, with every other step finished, so that a rerun of the failed
      # tests has the gate's cores to itself.
      notes = Enum.flat_map(outcomes, &diagnose(&1, suite))

      failed_files =
        for {{name, :failed, _code, _output}, outcome} <- Enum.zip(suite_results, outcomes),
            into: %{},
            do: {name, outcome.failed_files}

      {order_like(steps, head_results ++ tail_results ++ suite_results), warnings, notes,
       failed_files}
    end
  end

  defp diagnose(outcome, suite) do
    case Suite.diagnose(outcome, Map.to_list(suite)) do
      {notes, ""} ->
        notes

      {notes, output} ->
        print_block(block_header("rerun alone", "  mix #{outcome.command} --failed"), output)
        notes
    end
  end

  # Overlapping the static checks is only safe against a build the gate has
  # established, so a step list without a compile barrier keeps them in
  # sequence.
  defp run_tail([], tail, cmd_fun, _capture_fun), do: {run_steps(tail, false, cmd_fun, []), []}

  defp run_tail(_head, tail, cmd_fun, {capture_fun, beside_suite?}) do
    {writers, readers} = Enum.split_with(tail, &writes_build?/1)
    writer_results = run_steps(writers, false, cmd_fun, [])
    {reader_results, warnings} = run_concurrently(readers, capture_fun, beside_suite?)
    {writer_results ++ reader_results, warnings}
  end

  # Each step's output is printed as it finishes rather than in declared order,
  # so a fast failure is on screen while credo and dialyzer are still running.
  # The suite's task prints its own block at the same time, so each block goes
  # out as one write (`print_block/2`) to keep the two from interleaving.
  defp run_concurrently([], _capture_fun, _beside_suite?), do: {[], []}

  defp run_concurrently(steps, capture_fun, beside_suite?) do
    names = Enum.map_join(steps, ", ", fn {name, _args, _env} -> name end)

    Mix.shell().info([
      :bright,
      "\n==> #{names}",
      :reset,
      :faint,
      "  (concurrently; each step's output follows as it finishes)"
    ])

    steps
    |> Tasks.async_stream(
      fn {name, args, env} ->
        extra_env = if beside_suite?, do: beside_suite_env(args), else: []
        {name, args, capture_fun.(args, env, extra_env)}
      end,
      max_concurrency: length(steps),
      ordered: false,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, {name, args, {output, code}}} ->
      print_block(block_header(name, "  mix #{Enum.join(args, " ")}"), output)
      result = name |> status({output, code}) |> announce()
      {result, announce_warnings(name, warnings(output))}
    end)
    |> Enum.unzip()
    |> then(fn {results, warnings} -> {results, List.flatten(warnings)} end)
  end

  @doc """
  The warnings a step's output carries without failing it: one line per module
  over a soft limit of `CredoChecks.LargeModules` or `CredoChecks.WideModules`,
  found by the prefix both put at the start of the message (`@warning_marker`,
  which their tests hold equal to the checks' own). Credo prints each issue's
  first line with a gutter in front of the message, so the line is returned
  from the marker on.
  """
  @spec warnings(String.t()) :: [String.t()]
  def warnings(output) do
    for line <- String.split(output, "\n"),
        [_gutter, warning] <- [String.split(line, @warning_marker, parts: 2)],
        do: String.trim_trailing(@warning_marker <> warning)
  end

  @doc false
  @spec warning_marker() :: String.t()
  def warning_marker, do: @warning_marker

  # Plain text, like `announce/1`, so `mix.sh -p` forwards it as it arrives.
  defp announce_warnings(_name, []), do: []

  defp announce_warnings(name, warnings) do
    IO.puts("#{@result_prefix}warn #{name} (#{length(warnings)})")
    Enum.map(warnings, &{name, &1})
  end

  # The summary reads as the gate's running order, not as the order results
  # happened to arrive, so a backgrounded step keeps its declared position.
  defp order_like(steps, results) do
    by_name = Map.new(results, fn {name, _status, _code, _output} = result -> {name, result} end)

    Enum.flat_map(steps, fn {name, _args, _env} ->
      case Map.fetch(by_name, name) do
        {:ok, result} -> [result]
        :error -> []
      end
    end)
  end

  defp start_background({name, args, env}, suite) do
    plan = suite.plan.()

    Mix.shell().info([
      :bright,
      "\n==> #{name}",
      :reset,
      :faint,
      "  mix #{Enum.join(args, " ")}  (#{CpuBudget.describe(plan)}in the background; output follows when it finishes)"
    ])

    File.touch!(suite.marker)

    task =
      Tasks.async(fn ->
        outcome = run_marked(args, env, plan, suite)
        announce(status(name, {outcome.output, outcome.code}))
        print_block(block_header(name, "  (background output)"), outcome.output)
        outcome
      end)

    {name, task}
  end

  # The marker goes even if the suite raises, or dialyzer would wait on it.
  defp run_marked(args, env, plan, suite) do
    Suite.run(args, env, plan, Map.to_list(suite))
  after
    File.rm(suite.marker)
  end

  # No timeout: the step takes as long as it takes, and a run that has already
  # spent minutes on the static checks should not throw away a nearly finished
  # suite over a deadline nobody could set correctly.
  defp join({name, task}) do
    outcome = Task.await(task, :infinity)
    {status(name, {outcome.output, outcome.code}), outcome}
  end

  defp block_header(name, detail), do: [:bright, "\n==> #{name}", :reset, :faint, detail]

  # The IO server handles one request at a time, so a block sent as a single
  # write cannot have another step's output land between its header and body.
  # Formatted the way `Mix.shell().info/1` does, colour only on a terminal.
  defp print_block(header, output), do: IO.write([IO.ANSI.format(header), "\n", output])

  # A finished step, with its output for `Failures`. Callers of `run/3` see it
  # without the output, as a `t:result/0`.
  defp status(name, {output, 0}), do: {name, :passed, 0, output}
  defp status(name, {output, code}), do: {name, :failed, code, output}

  # Plain text, never coloured: a line that starts with an escape sequence would
  # no longer start with the prefix `mix.sh` matches on.
  defp announce({name, :passed, _code, _output} = result) do
    IO.puts("#{@result_prefix}ok #{name}")
    result
  end

  defp announce({name, :failed, code, _output} = result) do
    IO.puts("#{@result_prefix}failed #{name} (#{code})")
    result
  end

  # Everything up to and including the last barrier runs in the foreground, so
  # a backgrounded step can never start against a build the gate has not yet
  # established.
  defp split_after_last_barrier(steps) do
    case Enum.find_index(Enum.reverse(steps), fn {name, _args, _env} -> barrier?(name) end) do
      nil -> {[], steps}
      offset -> Enum.split(steps, length(steps) - offset)
    end
  end

  defp background?(step), do: suite?(step)

  # Steps that can rewrite `_build/dev` and so must not overlap the steps that
  # read it. Keyed off the command for the same reason as `background?/1`.
  defp writes_build?({_name, ["gettext.check" | _rest], _env}), do: true
  defp writes_build?(_step), do: false

  defp broken?(results), do: Enum.any?(results, &match?({_name, :skipped, _code, _output}, &1))

  defp run_steps([], _fail_fast?, _cmd_fun, acc), do: Enum.reverse(acc)

  defp run_steps([{name, args, env} | rest], fail_fast?, cmd_fun, acc) do
    Mix.shell().info([:bright, "\n==> #{name}", :reset, :faint, "  mix #{Enum.join(args, " ")}"])

    result = name |> status(cmd_fun.(args, env)) |> announce()

    acc = [result | acc]

    cond do
      match?({_step, :passed, _code, _output}, result) ->
        run_steps(rest, fail_fast?, cmd_fun, acc)

      barrier?(name) ->
        Enum.reverse([{"(skipped)", :skipped, 0, ""} | acc])

      fail_fast? ->
        Enum.reverse(acc)

      true ->
        run_steps(rest, fail_fast?, cmd_fun, acc)
    end
  end

  defp barrier?(name), do: String.starts_with?(name, @barrier_prefix)

  # What each audit of a live registry prints when it could not get an answer.
  # Under the load of a full gate, or on a flaky connection, the request can
  # fail, which fails the step without any finding.
  @registry_failures %{
    "hex.audit" => "Failed to fetch record",
    "npm.audit" => "audit endpoint returned an error"
  }
  @registry_commands Map.keys(@registry_failures)

  # A compile step also fails on a warning located in a path dependency.
  # `mix deps.compile` always compiles a dependency with
  # `--no-warnings-as-errors`, so the flag on the step reaches this project's
  # own modules only, and a warning in a sibling checkout this workspace owns
  # would otherwise scroll past a green step. Warnings in fetched packages are
  # left alone: they are not ours to fix.
  @doc false
  @spec cmd([String.t()], atom()) :: {String.t(), non_neg_integer()}
  def cmd(["compile" | _rest] = args, env) do
    {output, code} = stream(args, env)
    warned = dependency_warnings(output, path_dependencies())

    if code == 0 and warned != [] do
      Mix.shell().error(
        "Warnings in path dependencies: #{Enum.map_join(warned, ", ", &to_string/1)}. " <>
          "Mix compiles dependencies without --warnings-as-errors, so this step fails on them instead."
      )

      {output, 1}
    else
      {output, code}
    end
  end

  def cmd([command | _rest] = args, env) when command in @registry_commands do
    {output, code} = capture(args, env, [])
    IO.write(output)
    {output, code}
  end

  def cmd(args, env), do: stream(args, env)

  # Shows the output as it arrives and returns it too.
  defp stream(args, env) do
    {tee, code} =
      System.cmd("mix", args,
        into: %Tee{},
        stderr_to_stdout: true,
        env: [{"MIX_ENV", to_string(env)} | step_env(args)]
      )

    {Tee.output(tee), code}
  end

  @registry_attempts 3
  @registry_pause_ms 5_000

  # The concurrent counterpart to `cmd/2`: the same invocation, with the output
  # collected rather than streamed so it can be printed in one block when the
  # step finishes.
  @doc false
  @spec capture([String.t()], atom(), [{String.t(), String.t()}]) ::
          {String.t(), non_neg_integer()}
  def capture(args, env, extra_env) do
    {command, argv} =
      args |> launcher() |> admitted(args, System.get_env("MIX_STEP_ADMISSION"), suite_marker())

    run = fn ->
      System.cmd(command, argv, stderr_to_stdout: true, env: command_env(args, env, extra_env))
    end

    retry_registry(args, run, @registry_attempts)
  end

  # A variable in `extra_env` replaces the step's own rather than being set
  # twice, so a cap beside the suite overrides dialyzer's usual one.
  @doc false
  @spec command_env([String.t()], atom(), [{String.t(), String.t()}]) ::
          [{String.t(), String.t()}]
  def command_env(args, env, extra_env) do
    Enum.reduce(extra_env, [{"MIX_ENV", to_string(env)} | step_env(args)], fn var, acc ->
      List.keystore(acc, elem(var, 0), 0, var)
    end)
  end

  # Only a registry that gave no answer is retried (a real advisory is reported
  # at once), after a pause that lets the registry or the machine recover.
  @doc false
  @spec retry_registry(
          [String.t()],
          (-> {String.t(), non_neg_integer()}),
          pos_integer(),
          non_neg_integer()
        ) :: {String.t(), non_neg_integer()}
  def retry_registry([command | _rest] = args, run, attempts_left, pause_ms \\ @registry_pause_ms) do
    {output, code} = result = run.()

    if code != 0 and attempts_left > 1 and registry_failure?(command, output) do
      Process.sleep(pause_ms)
      retry_registry(args, run, attempts_left - 1, pause_ms)
    else
      result
    end
  end

  defp registry_failure?(command, output) do
    case @registry_failures do
      %{^command => message} -> String.contains?(output, message)
      _other -> false
    end
  end

  # Keyed off the command, as `suite?/1` is, so a niced step can never be the
  # suite's parent: `nice` reaches every process a step starts, and the test
  # partitions must keep the default priority. Where `nice` is missing the step
  # simply runs at the default priority, as it did before.
  @nice_increment "10"

  @doc false
  @spec launcher([String.t()]) :: {String.t(), [String.t()]}
  def launcher([command | _rest] = args) when command in @suite_commands, do: {"mix", args}

  def launcher(args) do
    case System.find_executable("nice") do
      nil -> {"mix", args}
      nice -> {nice, ["-n", @nice_increment, "mix" | args]}
    end
  end

  # Dialyzer beside the suite is the gate's memory peak, and whether the machine
  # has room for both depends on what else is running. The workspace `mix.sh`
  # keeps the memory ledger that knows, and exports `MIX_STEP_ADMISSION` with its
  # own path to a gate it started: dialyzer is then launched through it, which
  # starts it at once when there is room and otherwise when room appears or the
  # suite ends, whichever is first. The marker file tells it which: it exists
  # while the suite runs. Without the variable dialyzer simply starts.
  @doc false
  @spec admitted({String.t(), [String.t()]}, [String.t()], String.t() | nil, Path.t()) ::
          {String.t(), [String.t()]}
  def admitted({command, argv}, [step | _rest], wrapper, marker)
      when step in ~w[dialyzer dialyzer.incremental] and wrapper not in [nil, ""],
      do: {wrapper, ["--admit", marker, command | argv]}

  def admitted(launch, _args, _wrapper, _marker), do: launch

  # One per gate, so that gates in other checkouts cannot release its dialyzer.
  defp suite_marker, do: Path.join(System.tmp_dir!(), "precommit-suite-#{System.pid()}")

  # Dialyzer sizes its analysis worker pool to
  # `erlang:system_info(schedulers_online)` (`dialyzer_utils:parallelism/0`,
  # consumed by the regulator in `dialyzer_coordinator`), so the count decides
  # how much of the analysis runs at once.
  #
  # The number is a speed setting, not a memory guard: a warm run holds 4.2G to
  # 5.4G whether it is handed 4 schedulers or 16. Building a PLT from scratch,
  # which this step does when a dependency or the toolchain moves, peaks near
  # 13G, so the memory guard is the systemd scope in the workspace `mix.sh`,
  # which bounds the whole process tree however much dialyzer asks for.
  # Measured on Core on a 16-core host, median wall clock of three runs: 92s at
  # 4, 77s at 8, 92s at 16, the last losing to coordination overhead. The cap is
  # never more than the cores the run may use (`System.schedulers_online/0`,
  # which honours a CPU quota).
  #
  # The cap is keyed off the command rather than the step's display name, and set
  # here rather than for the run as a whole, so the test suite in the same
  # `mix precommit` keeps every core. `MIX_DIALYZER_SCHEDULERS` overrides it,
  # matching the flag of the same name in the workspace `mix.sh`.
  #
  # Both task names are matched. The gate runs `dialyzer.incremental`, while
  # `dialyzer` remains available as a cross-check of the incremental mode, and
  # a cap that quietly stopped applying to either would be invisible: the run
  # would simply get slower.
  @doc false
  @spec step_env([String.t()]) :: [{String.t(), String.t()}]
  def step_env([command | _rest]) when command in ~w[dialyzer dialyzer.incremental] do
    schedulers =
      System.get_env("MIX_DIALYZER_SCHEDULERS") ||
        Integer.to_string(dialyzer_schedulers(System.schedulers_online()))

    [{"ERL_FLAGS", erl_flags(schedulers)}]
  end

  def step_env(_args), do: []

  # The static checks that run concurrently with the suite each start a BEAM
  # of their own, and a BEAM starts one scheduler per core it may use. The
  # suite's partitions are already sized to use those cores between them (see
  # `Tymeslot.Precommit.CpuBudget`), so credo, sobelow, xref and the rest,
  # each with a full complement of schedulers on top, oversubscribed the run
  # several times over: some forty schedulers on a ten-core quota, thrashing
  # and throttled. Beside the suite they get two each instead; they are mostly
  # Mix boot plus one tool, and their wall clock hides behind the suite's.
  #
  # Dialyzer gets half the cores instead, up to its usual cap (`capture/3` lets
  # this environment replace the one from `step_env/1`). An ordinary change
  # re-analyses hundreds of modules, which at two schedulers takes minutes and
  # regularly outlasts the suite, and it runs under `nice`, so it takes from the
  # partitions mostly what they leave idle. `MIX_DIALYZER_SCHEDULERS`, when set,
  # still decides on its own. Without a suite in the run (an `--affected` diff
  # that reaches none), the checks have the machine to themselves and keep their
  # usual caps.
  @doc false
  @spec beside_suite_env([String.t()]) :: [{String.t(), String.t()}]
  def beside_suite_env([command | _rest]) when command in ~w[dialyzer dialyzer.incremental] do
    if System.get_env("MIX_DIALYZER_SCHEDULERS") do
      []
    else
      [{"ERL_FLAGS", erl_flags(beside_suite_dialyzer_schedulers(System.schedulers_online()))}]
    end
  end

  def beside_suite_env(_args),
    do: [{"ERL_FLAGS", erl_flags(min(@beside_suite_schedulers, System.schedulers_online()))}]

  @doc false
  @spec beside_suite_dialyzer_schedulers(pos_integer()) :: pos_integer()
  def beside_suite_dialyzer_schedulers(cores),
    do: cores |> div(2) |> max(@beside_suite_schedulers) |> dialyzer_schedulers() |> min(cores)

  # A scheduler count is appended to the inherited ERL_FLAGS rather than set in
  # their place, so the flags the workspace `mix.sh` starts every BEAM with
  # (busy-waiting off) reach the partitions and the capped steps too. The BEAM
  # takes the last `+S` it is given, so an inherited count is overridden.
  @doc false
  @spec erl_flags(pos_integer() | String.t()) :: String.t()
  def erl_flags(schedulers) do
    String.trim("#{System.get_env("ERL_FLAGS")} +S #{schedulers}:#{schedulers}")
  end

  @doc false
  @spec dependency_warnings(String.t(), [atom()]) :: [atom()]
  def dependency_warnings(_output, []), do: []

  def dependency_warnings(output, apps) do
    names = Map.new(apps, &{Atom.to_string(&1), &1})

    # The compiler names a dependency's file as `(app version) path:line`,
    # on the location line under each warning it prints.
    ~r/^[\s│├└─]*\(([a-z][a-z0-9_]*) [^\s)]+\) \S+:\d+/mu
    |> Regex.scan(output, capture: :all_but_first)
    |> Enum.flat_map(fn [name] -> List.wrap(names[name]) end)
    |> Enum.uniq()
  end

  defp path_dependencies do
    for {app, PathSCM} <- Project.deps_scms(), do: app
  end

  @doc false
  @spec dialyzer_schedulers(pos_integer()) :: pos_integer()
  def dialyzer_schedulers(cores), do: min(@dialyzer_schedulers, cores)

  defp report(results, details, skipped, warnings) do
    Mix.shell().info([:bright, "\nSummary", :reset])

    Enum.each(results, fn
      {name, :passed, _code} ->
        Mix.shell().info(["  ", :green, "ok      ", :reset, detailed(name, details)])

      {name, :failed, code} ->
        Mix.shell().info(["  ", :red, "failed  ", :reset, "#{detailed(name, details)} (#{code})"])

      {_name, :skipped, _code} ->
        Mix.shell().info(["  ", :faint, "skipped remaining steps: the build is broken", :reset])
    end)

    report_not_run(skipped)
    report_warnings(warnings)
  end

  # One line per reason: a narrowed run leaves most steps out, usually for the
  # same few reasons, and a line for each would bury the steps that ran.
  defp report_not_run(skipped) do
    names = Enum.group_by(skipped, &elem(&1, 1), &elem(&1, 0))

    for reason <- skipped |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
      steps = Enum.join(names[reason], ", ")
      Mix.shell().info(["  ", :faint, "not run  ", :reset, steps, :faint, " (#{reason})", :reset])
    end
  end

  defp detailed(name, details) do
    case details do
      %{^name => detail} -> "#{name}: #{detail}"
      _none -> name
    end
  end

  # Printed after the step lines so a passing run ends on them rather than
  # leaving them in a step's block further up, where they scroll past.
  defp report_warnings([]), do: :ok

  defp report_warnings(warnings) do
    Mix.shell().info([:bright, "\nWarnings", :reset, :faint, "  (not failing the run)", :reset])

    Enum.each(warnings, fn {name, warning} ->
      Mix.shell().info(["  ", :yellow, "warn    ", :reset, name, ": ", warning])
    end)
  end

  defp report_notes([]), do: :ok

  defp report_notes(notes) do
    Mix.shell().info([:bright, "\nSuite", :reset, :faint, "  (notes; the result stands)", :reset])
    Enum.each(notes, &Mix.shell().info(["  ", &1]))
  end
end
