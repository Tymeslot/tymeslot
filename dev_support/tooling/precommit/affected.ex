defmodule Tymeslot.Precommit.Affected do
  @moduledoc """
  Narrows the gate to the steps a diff can affect, for `mix precommit --affected`.

  The full gate is for large changes, main and releases. For everything else,
  most of its steps cannot be affected by most diffs, and the suite is the only step that costs
  real time, so this keeps the gate's shape and drops what the diff cannot
  reach:

    * **both compiles, gettext and xref** run whenever anything that can
      reach the Elixir build changed. They are seconds when nothing relevant
      moved (gettext skips its own work), and xref's input, a new `alias`,
      `import` or struct reference, is not visible from paths alone.
    * **format and credo** check only the changed files they would check in a
      full run (see *Format and Credo*), and are skipped when there are none.
    * **deps.unlock, deps.audit, sobelow, migrations, workflows, css tokens
      and the JavaScript suite** run only when the diff touches the files
      they read.
    * **hex.audit** never runs: it reads the live Hex registry, not the
      diff, so no diff can tell whether its answer moved. The full gate
      runs it.
    * **npm.audit** reads the live npm registry too, but runs when a
      `package.json` or `package-lock.json` changed, so that a dependency
      bump shows it cleared the advisories it was meant to. Otherwise the
      full gate runs it.
    * **dialyzer** never runs either. The module graph is dense enough that
      an ordinary change re-analyses hundreds of modules, which makes it the
      step that decides how long the gate takes, while it rarely fails. The
      full gate and CI run it.
    * **The suite** is narrowed by `Tymeslot.TestAffected.Selection`, the engine
      behind `mix test.affected`, and inherits its rule of widening to the full
      suite rather than guessing.

  ## What the diff is measured from

  The base the run was given, unless a step already ran on a tree in between and
  covered the same diff: then only what changed since is checked, plus the test
  files that failed in that run. So after a failed gate and a small fix, the
  same command repeats only what the fix can reach.
  `Tymeslot.Precommit.StartingPoint` decides this for each step.

  ## Changes upstream

  The repository that consumes Core as a path dependency cannot see a Core
  change in its own diff, yet its build and suite run against it. The caller
  therefore passes the path dependency's checkout as `:upstream_dir`. Any Core
  change that reaches the Elixir build keeps the static steps running, and the
  suite takes what `Tymeslot.TestAffected.Selection` carries over: this
  repository's tests in the domains the Core change reaches, the directory
  named by `:upstream_tests`, or the full suite when the Core change widens.

  ## Format and Credo

  Repo-wide, `credo --strict` costs around 80 seconds against 11 on a couple of
  files, so under `--affected` both run on the changed files alone, filtered
  to the ones the full run would read (the formatter's `inputs`, Credo's
  `included` minus `excluded`). They fall back to the whole repository when a
  file that changes their verdict on *unchanged* files moved:

    * **format**: a `.formatter.exs`, or `mix.exs`/`mix.lock`, which decide
      the plugins and the `import_deps` rules.
    * **credo**: `.credo.exs`, `mix.exs`/`mix.lock`, `config/` (read by
      `ObanQueueDeclared`), the custom checks and the modules `.credo.exs`
      requires (`dev_support/credo_checks/`, `tag_taxonomy.ex`,
      `global_config_templates.ex`), or a component declaring a `:global`
      attribute, which decides what `NoNativeTitle` flags in its callers. The
      same Core files count from the consuming repository, which loads them,
      along with Core's `config/config.exs`.

  A Core change with none of those leaves the consuming repository's format
  and Credo unrun, since neither reads Core's code. One cross-file check is
  not covered: `DuplicatedCode` compares the files it is given, so a new
  duplicate of an unchanged file is caught by the full gate and CI only.

  `select/4` is pure and takes one diff; `narrow/2` reads git and the disk
  through `Tymeslot.TestAffected.Workspace`, calls it once for each starting
  point, and prints the plan it arrived at.
  """

  alias Tymeslot.Precommit.PassRecord
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.Precommit.StartingPoint
  alias Tymeslot.TestAffected.Selection
  alias Tymeslot.TestAffected.Workspace

  @typedoc """
  The narrowed gate, and why each dropped step was dropped. `suite` is nil when
  the steps include no suite.
  """
  @type t :: %{
          steps: [Runner.step()],
          skipped: [{name :: String.t(), reason :: String.t()}],
          suite: Selection.plan() | nil
        }

  @typedoc """
  The gate as `narrow/2` returns it: `claims` says what each step's result will
  vouch for (see `Tymeslot.Precommit.PassRecord`), and `details` what a step
  narrowed since its last run was given to check, for the summary.
  """
  @type narrowed :: %{
          steps: [Runner.step()],
          skipped: [{name :: String.t(), reason :: String.t()}],
          suite: Selection.plan() | nil,
          claims: %{String.t() => PassRecord.claim()},
          details: %{String.t() => String.t()}
        }

  @migration_flags ~w[--include migrations]

  @dep_files ~w[mix.exs mix.lock]
  @workflow_prefixes ~w[.github/workflows/ .gitea/workflows/]
  @migration_prefixes ~w[priv/repo/migrations/ priv/saas_repo/migrations/]
  @css_prefixes ~w[assets/css/scheduling/ scripts/test_css_tokens.sh dev_support/tooling/mix/tasks/css.check_tokens.ex]

  # What Vitest reads: the sources and their tests, and the files that decide
  # which packages and settings it runs with. Stylesheets are not among them.
  @js_prefixes ~w[assets/js/ assets/vendor/]
  @js_files ~w[
    assets/package.json
    assets/package-lock.json
    assets/vitest.config.js
    assets/vitest.setup.js
  ]

  # Every npm project in either repository: Core's assets/, and the consuming
  # repository's assets and dev tooling.
  @npm_files ~w[package.json package-lock.json]

  # Sobelow reads the web layer, configuration, and anything handling params,
  # uploads or auth. The last group has no single home, so it is matched by
  # name: an over-match only runs a step that takes seconds.
  @security_prefixes ~w[config/ .sobelow-conf]
  @security_names ~r/_web\/|auth|upload|security|webhook|plug|session|token/

  # What makes format or Credo's verdict on an unchanged file move, here and
  # (for Credo) in the path dependency this repository loads its checks from.
  @format_wide_files ~w[mix.exs mix.lock]
  @credo_wide_files ~w[.credo.exs mix.exs mix.lock]
  @credo_wide_prefixes ~w[
    config/
    dev_support/credo_checks/
    test/support/tag_taxonomy.ex
    test/support/global_config_templates.ex
  ]
  @upstream_credo_wide_prefixes ~w[
    config/config.exs
    dev_support/credo_checks/
    test/support/tag_taxonomy.ex
    test/support/global_config_templates.ex
  ]
  @global_attr ~r/\battr\s+:\w+,\s*:global\b/

  # Keyed off the command rather than the step's display name, matching
  # `Tymeslot.Precommit.Runner`: the name is a label, the command is the
  # contract.
  @conditions %{
    "deps.unlock" => {:deps, "mix.exs and mix.lock unchanged"},
    "deps.audit" => {:deps, "mix.exs and mix.lock unchanged"},
    "hex.audit" => {:never, "reads the live Hex registry; the full gate runs it"},
    "npm.audit" => {:npm, "no npm lockfile changed"},
    "dialyzer.incremental" =>
      {:never, "too slow for a targeted run; the full gate and CI run it"},
    "sobelow" => {:security, "no web, config, auth or upload code changed"},
    "excellent_migrations.check_safety" => {:migrations, "no migration changed"},
    "actionlint" => {:workflows, "no workflow changed"},
    "css.check_tokens" => {:css, "no booking-theme CSS changed"},
    "test.js" => {:js, "no JavaScript changed"}
  }

  @doc """
  Narrows `steps` against the working tree, printing what it chose and why.

  `:base` widens the diff to every commit since the branch left it, as for
  `mix test.affected --base`. `:upstream_dir` is the checkout of the path
  dependency whose changes this repository builds against, if any, and
  `:upstream_tests` the directory of this repository's tests that check the
  two against each other. `:record` is the `Tymeslot.Precommit.PassRecord` of
  earlier runs, opened with the same base; without it every step is measured
  from the base.
  """
  @spec narrow([Runner.step()], keyword()) :: narrowed()
  def narrow(steps, opts) do
    base = Keyword.get(opts, :base)
    upstream_dir = Keyword.get(opts, :upstream_dir)
    changed = Workspace.changed_files(base)
    upstream = if upstream_dir, do: Workspace.changed_files(base, upstream_dir), else: []
    starts = StartingPoint.all(Keyword.get(opts, :record), steps, {changed, upstream})

    narrowed =
      select_from(steps, starts, Workspace.index(),
        upstream_index: upstream_index(upstream_dir, starts),
        upstream_tests: Keyword.get(opts, :upstream_tests),
        lint_inputs: Workspace.lint_inputs()
      )

    report(steps, changed, upstream, narrowed)
    narrowed
  end

  defp upstream_index(dir, starts) do
    if Enum.any?(starts, fn {_name, start} -> start.upstream != [] end), do: Workspace.index(dir)
  end

  @doc """
  Narrows each of `steps` to the diff of its own starting point in `starts`
  (see `Tymeslot.Precommit.StartingPoint`). `opts` are those of `select/4` that
  do not depend on the diff.
  """
  @spec select_from(
          [Runner.step()],
          %{String.t() => StartingPoint.t()},
          Selection.index(),
          keyword()
        ) :: narrowed()
  def select_from(steps, starts, index, opts) do
    selections =
      steps
      |> Enum.group_by(fn step -> Map.take(starts[step_name(step)], [:changed, :upstream]) end)
      |> Enum.map(fn {diff, group} ->
        select(
          group,
          diff.changed,
          index,
          [upstream: diff.upstream, owed: owed(group, starts)] ++ opts
        )
      end)

    run = for %{steps: kept} <- selections, step <- kept, into: %{}, do: {step_name(step), step}
    reasons = selections |> Enum.flat_map(& &1.skipped) |> Map.new()

    %{
      steps: for(step <- steps, kept = run[step_name(step)], do: kept),
      skipped: skipped(steps, reasons, starts),
      suite: Enum.find_value(selections, & &1.suite),
      claims: by_name(steps, run, starts, &claim/3),
      details: by_name(steps, run, starts, &detail/3)
    }
  end

  # What `fun` says of each step that runs, given the step as declared, as
  # narrowed, and its starting point.
  defp by_name(steps, run, starts, fun) do
    for step <- steps,
        name = step_name(step),
        kept = run[name],
        value = fun.(step, kept, starts[name]),
        into: %{},
        do: {name, value}
  end

  defp owed(steps, starts) do
    Enum.find_value(steps, fn step ->
      if Runner.suite?(step), do: Map.take(starts[step_name(step)], [:failed, :migrations?])
    end)
  end

  defp skipped(steps, reasons, starts) do
    for {name, [command | _args], _env} <- steps, reason = reasons[name] do
      start = starts[name]

      # A step left to the full gate was not measured against anything, unless
      # it passed on this very tree.
      if match?({:never, _reason}, @conditions[command]) and start.changed ++ start.upstream != [],
        do: {name, reason},
        else: {name, StartingPoint.skip_reason(start, reason)}
    end
  end

  # A step run with nothing but its declared arguments checked the whole
  # repository, whatever diff called for it.
  defp claim({_name, declared, _env} = step, {_kept_name, args, _kept_env}, start) do
    covers = if args -- @migration_flags == declared, do: :all, else: start.covers

    PassRecord.claim(
      step,
      covers,
      Runner.suite?(step) and (start.migrations? or "--include" in args)
    )
  end

  defp detail({_name, declared, _env} = step, {_kept_name, args, _kept_env}, start) do
    count = length((args -- @migration_flags) -- declared)

    with from when is_binary(from) <- StartingPoint.describe(start) do
      cond do
        Runner.suite?(step) and count == 0 -> "full suite (#{from})"
        Runner.suite?(step) -> "#{count} test #{pluralise(count, "file")} (#{from})"
        count == 0 -> nil
        true -> "#{count} #{pluralise(count, "file")} (#{from})"
      end
    end
  end

  defp report(steps, changed, upstream, narrowed) do
    upstream_note = if upstream == [], do: "", else: ", #{length(upstream)} in Core"

    Mix.shell().info([
      :bright,
      "precommit --affected",
      :reset,
      ": #{length(changed)} changed #{pluralise(length(changed), "file")}#{upstream_note}"
    ])

    if narrowed.suite, do: Mix.shell().info("  suite: #{describe_suite(steps, narrowed)}")
  end

  defp describe_suite(steps, %{suite: suite, details: details}) do
    {name, _args, _env} = Enum.find(steps, &Runner.suite?/1)
    details[name] || describe_plan(suite)
  end

  defp describe_plan(%{scope: :nothing}), do: "not run, no change reaches it"

  defp describe_plan(%{scope: :full_suite, reasons: reasons}),
    do: "full (#{Enum.join(reasons, "; ")})"

  defp describe_plan(%{scope: :selection, files: files}),
    do:
      "#{length(files)} test #{pluralise(length(files), "file")} (`mix test.affected --explain` for why)"

  defp pluralise(1, word), do: word
  defp pluralise(_count, word), do: word <> "s"

  @doc """
  Narrows `steps` to the ones `changed` can affect.

  `changed` are this repository's changed paths, `index` its suite (see
  `Tymeslot.TestAffected.Workspace`). `:upstream` lists the path dependency's
  changed paths and defaults to none; `:upstream_index` is that dependency's
  index, required when `:upstream` is not empty, and `:upstream_tests` is
  passed through to `Tymeslot.TestAffected.Selection.plan/3`. `:owed` names the
  test files to run whatever changed, as `%{failed: files, migrations?: bool}`.
  """
  @spec select([Runner.step()], [String.t()], Selection.index(), keyword()) :: t()
  def select(steps, changed, index, opts \\ []) do
    upstream = Keyword.get(opts, :upstream, [])

    ctx = %{
      changed: changed,
      upstream: upstream,
      index: index,
      upstream_index: Keyword.get(opts, :upstream_index),
      lint_inputs: Keyword.get(opts, :lint_inputs),
      build_changed?: Enum.any?(changed ++ upstream, &reaches_build?/1),
      suite: if(Enum.any?(steps, &Runner.suite?/1), do: suite(changed, index, opts))
    }

    {kept, skipped} =
      Enum.reduce(steps, {[], []}, fn step, {kept, skipped} ->
        case decide(step, ctx) do
          {:run, step} -> {[step | kept], skipped}
          {:skip, reason} -> {kept, [{step_name(step), reason} | skipped]}
        end
      end)

    %{steps: Enum.reverse(kept), skipped: Enum.reverse(skipped), suite: ctx.suite}
  end

  defp decide({_name, [command | _rest], _env} = step, ctx) do
    cond do
      Runner.suite?(step) -> test_step(step, ctx.suite)
      command in ["format", "credo"] and ctx.lint_inputs != nil -> lint_step(step, command, ctx)
      true -> decide_static(step, command, ctx.changed, ctx.build_changed?)
    end
  end

  defp decide_static(step, command, changed, build_changed?) do
    case Map.fetch(@conditions, command) do
      {:ok, {input, reason}} ->
        if Enum.any?(changed, &touches?(input, &1)), do: {:run, step}, else: {:skip, reason}

      :error ->
        if build_changed?, do: {:run, step}, else: {:skip, "no Elixir-relevant file changed"}
    end
  end

  # Format and Credo on the changed files they read, or on the whole
  # repository when something that moves their verdict on other files changed.
  defp lint_step({name, args, env} = step, tool, ctx) do
    files = Enum.filter(ctx.changed, &MapSet.member?(Map.fetch!(ctx.lint_inputs, tool), &1))

    cond do
      lint_wide?(tool, ctx) -> {:run, step}
      files == [] -> {:skip, "no file it checks changed"}
      true -> {:run, {name, args ++ files, env}}
    end
  end

  defp lint_wide?("format", ctx),
    do:
      Enum.any?(ctx.changed, &(&1 in @format_wide_files or Path.basename(&1) == ".formatter.exs"))

  defp lint_wide?("credo", ctx) do
    Enum.any?(ctx.changed, fn path ->
      path in @credo_wide_files or String.starts_with?(path, @credo_wide_prefixes) or
        declares_global?(path, ctx.index)
    end) or
      Enum.any?(ctx.upstream, fn path ->
        String.starts_with?(path, @upstream_credo_wide_prefixes) or
          declares_global?(path, ctx.upstream_index)
      end)
  end

  defp declares_global?(_path, nil), do: false

  defp declares_global?(path, index),
    do: String.starts_with?(path, "lib/") and Map.get(index.sources, path, "") =~ @global_attr

  defp test_step(_step, %{scope: :nothing}),
    do: {:skip, "no change reaches the Elixir suite"}

  defp test_step({name, args, env}, %{scope: :full_suite, include_migrations?: true}),
    do: {:run, {name, args ++ @migration_flags, env}}

  defp test_step(step, %{scope: :full_suite}), do: {:run, step}

  defp test_step({name, args, env}, %{scope: :selection, files: files} = suite) do
    flags = if suite.include_migrations?, do: @migration_flags, else: []
    {:run, {name, args ++ flags ++ files, env}}
  end

  defp suite(changed, index, opts) do
    upstream =
      case Keyword.get(opts, :upstream, []) do
        [] -> nil
        paths -> {paths, Keyword.fetch!(opts, :upstream_index)}
      end

    changed
    |> Selection.plan(index,
      upstream: upstream,
      upstream_tests: Keyword.get(opts, :upstream_tests)
    )
    |> add_owed(Keyword.get(opts, :owed))
  end

  # The full suite takes in every test file, but not the migration tests that
  # may be among the owed ones.
  defp add_owed(plan, owed) when owed == nil or owed.failed == [], do: plan

  defp add_owed(%{scope: :full_suite} = plan, owed),
    do: %{plan | include_migrations?: plan.include_migrations? or owed.migrations?}

  defp add_owed(plan, owed) do
    count = length(owed.failed)

    %{
      plan
      | scope: :selection,
        files: Enum.sort(Enum.uniq(plan.files ++ owed.failed)),
        include_migrations?: plan.include_migrations? or owed.migrations?,
        reasons: plan.reasons ++ ["#{count} #{pluralise(count, "file")} that failed last time"]
    }
  end

  defp reaches_build?(path), do: Selection.classify(path) != :ignore

  defp touches?(:never, _path), do: false
  defp touches?(:deps, path), do: path in @dep_files
  defp touches?(:workflows, path), do: String.starts_with?(path, @workflow_prefixes)
  defp touches?(:migrations, path), do: String.starts_with?(path, @migration_prefixes)
  defp touches?(:css, path), do: String.starts_with?(path, @css_prefixes)
  defp touches?(:npm, path), do: Path.basename(path) in @npm_files
  defp touches?(:js, path), do: String.starts_with?(path, @js_prefixes) or path in @js_files

  defp touches?(:security, path),
    do: String.starts_with?(path, @security_prefixes) or path =~ @security_names

  defp step_name({name, _args, _env}), do: name
end
