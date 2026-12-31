defmodule Mix.Tasks.Precommit do
  @shortdoc "Runs the whole verification gate and reports every failure"

  @moduledoc """
  Runs the Definition of Done in one command.

      $ mix precommit
      $ mix precommit --fail-fast
      $ mix precommit --only credo,dialyzer   # named steps only
      $ mix precommit --skip test,js          # all but these
      $ mix precommit --affected               # the working tree
      $ mix precommit --affected --base main   # the whole branch

  `--affected` runs only the steps the diff can reach, and narrows the suite
  the way `mix test.affected` does; `Tymeslot.Precommit.Affected` has the
  rules. It is the everyday gate. The full gate, without it, runs for large or
  wide-reaching changes, on main and before a release, because the narrowed
  suite misses cross-domain coupling that only the whole suite catches.

  After a failed `--affected` run and a fix, run the same command again: it
  checks what changed since each step's last run rather than the whole diff, and
  the test files that failed. `Tymeslot.Precommit.StartingPoint` has the rules.
  The full gate always runs everything.

  The browser suite (`mix test.e2e`) is no part of the gate. When the diff
  touches what it covers, `--affected` lists it as not run
  (`Tymeslot.Precommit.BrowserSuite`).

  `--only` and `--skip` pick steps by name, for a quick look at a few checks;
  `Tymeslot.Precommit.StepFilter` has the rules. A run with either is not the
  gate, since the steps it leaves out are exactly the ones it cannot vouch for.

  Every step remains individually runnable (`mix credo --strict`, `mix test`,
  and so on); this only removes the chance of applying the gate by halves.
  Run `./mix.sh precommit` from the workspace root to cover both repositories.

  ## Why every step runs

  A `mix` alias is a task chain, so the first task to raise aborts the rest and
  you learn about one failure per run. This task keeps going and prints a
  summary, so a single run tells you everything that needs fixing.

  The one exception is compilation. If `--warnings-as-errors` fails, credo, the
  tests and dialyzer would only report noise, so the run stops there and says
  so. This gate compiles twice, once per `MIX_ENV`: `:dev` first, then `:test`,
  since `elixirc_paths(:test)` additionally compiles `test/support` and CI
  compiles under a job-wide `MIX_ENV=test`. A warning confined to test-support
  code would otherwise pass here and only fail in CI. Both compile steps are
  barriers, for the same reason.

  A hard compile error never reaches that check: Mix has to compile the project
  to load this task at all, so it aborts first and prints the error on its own.
  Same information, one step earlier.

  ## Why the gate re-execs itself

  The run's memory and CPU limits live in the workspace `mix.sh`, which a plain
  `mix precommit` does not pass through. `Tymeslot.Precommit.Guard` puts the
  run inside those limits before any step starts; see it for how a wrapped run
  is recognised.

  ## Why dialyzer runs incrementally

  The step runs `dialyzer.incremental`, not `dialyzer`. A classic PLT is
  re-verified wholesale whenever dialyxir's `mix.lock`-and-applications hash
  moves, and re-analysed wholesale on every run regardless; an incremental PLT
  tracks per-module hashes and re-analyses only what changed (timings are in
  `Mix.Tasks.Dialyzer.Incremental`). Both modes give the same warnings, skips
  and exit status, so `mix dialyzer` remains the cross-check to run when a
  warning here looks wrong. `--list-unused-filters` is passed explicitly
  because the incremental task takes it as an argument rather than reading
  `:list_unused_filters` from the `dialyzer:` config.

  ## Why the suite is partitioned

  Synchronous modules dominate the suite's wall clock, so it is split into
  `mix test --partitions` runs sized to the cores the run may use: on an idle
  16-core host that takes it from 126s to about 60s.
  `PRECOMMIT_TEST_PARTITIONS` forces the count. See
  `Tymeslot.Precommit.CpuBudget` for the sizing and `Tymeslot.Precommit.Runner`
  for how partitions get their own databases.

  ## When the suite fails

  `mix test --failed` afterwards reruns every partition's failures. Before the
  summary, the gate also reruns them once itself, unpartitioned, and reports
  which passed alone and so are likely load-sensitive; the gate stays failed
  either way. `PRECOMMIT_RERUN_FAILED=0` skips that rerun, and it never runs for
  more than twenty failures. `Tymeslot.Precommit.FailedTests` has the details.
  A test that passes alone is recorded, and named in the summary once it has
  done so three times (`Tymeslot.Precommit.FlakyTests`).

  ## Why each step is a separate process

  Mix resolves `MIX_ENV` once, from the invoked task. The suite has to run in
  `:test` while dialyzer needs `:dev`, where dialyxir is declared and where the
  PLT is cached, so no single environment covers the whole gate. Shelling out
  gives each step the environment it needs and an honest exit code, at the cost
  of about a second of Mix boot per step.
  """

  use Mix.Task

  alias Tymeslot.Precommit.Affected
  alias Tymeslot.Precommit.BrowserSuite
  alias Tymeslot.Precommit.CpuBudget
  alias Tymeslot.Precommit.FailedTests
  alias Tymeslot.Precommit.Guard
  alias Tymeslot.Precommit.PassRecord
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.Precommit.StepFilter
  alias Tymeslot.Precommit.Timings
  alias Tymeslot.TestAffected.Workspace

  @steps [
    {"format", ~w[format --check-formatted], :dev},
    {"deps.unlock", ~w[deps.unlock --check-unused], :dev},
    {"compile", ~w[compile --warnings-as-errors], :dev},
    {"compile (test)", ~w[compile --warnings-as-errors], :test},
    # Catches user-facing copy that was written but never extracted. Nothing
    # else does: `GettextCompletenessTest` compares the `.po` catalogues
    # against the `.pot` templates, so a template that is itself stale looks
    # complete to it, and a whole feature's strings can reach a release
    # English-only in every other locale. It sits here because it is a compile
    # (the extractor is a compiler pass), so it belongs behind the two compile
    # barriers and in front of the steps that only read the build.
    #
    # `gettext.check` is `gettext.extract --check-up-to-date` with a digest of
    # the inputs that can change its answer, so a diff that cannot carry a
    # translatable string skips the recompile the extractor needs. CI runs the
    # extract task directly.
    {"gettext", ~w[gettext.check], :dev},
    {"credo", ~w[credo --strict], :dev},
    {"sobelow", ~w[sobelow], :dev},
    {"deps.audit", ~w[deps.audit], :dev},
    # mix_audit reads the advisory database frozen into its own release, so a
    # newly published advisory stays invisible to it until mix_audit ships
    # again. hex.audit asks the live Hex registry instead. Its answer changes
    # without any file here changing, so `--affected` never runs it.
    {"hex.audit", ~w[hex.audit], :dev},
    # The same check for the npm lockfile behind the Vitest suite, against the
    # live npm registry. `--affected` runs it only when a lockfile changed, to
    # show that a bump cleared what it was meant to.
    {"npm.audit", ~w[npm.audit], :dev},
    {"migrations", ~w[excellent_migrations.check_safety], :dev},
    {"workflows", ~w[actionlint], :dev},
    # The booking-theme CSS rules, colour literals included. Nothing else
    # checks them: the theme bundles are plain CSS the compiler never sees.
    {"css tokens", ~w[css.check_tokens], :dev},
    # A ratchet against compile coupling creeping in, not a ban on it. Some
    # files are compile-connected on purpose: the two video-provider
    # registries (`Bookings.Activation` needs its provider list as a literal
    # because it appears in a guard, and the video provider picker fails the
    # build when a provider has no group, mirroring the calendar picker, so a
    # newly registered provider cannot be missed), the theme registry, built
    # from the catalogue while it compiles, and the onboarding preview's
    # default theme. Lower the ceiling if any of them goes away.
    {"xref", ~w[xref graph --label compile-connected --fail-above 19], :dev},
    # `--warnings-as-errors` covers the test files themselves, which neither
    # compile step reaches: `mix test` compiles them as it loads them. A run
    # it fails can have no failing test, so `mix test --failed` reruns nothing.
    {"test", ~w[test --warnings-as-errors], :test},
    # Vitest, over the hooks under assets/js. `mix test` never reaches it, so
    # without this step a JavaScript change could pass the whole gate unrun.
    {"js", ~w[test.js], :dev},
    {"dialyzer", ~w[dialyzer.incremental --list-unused-filters], :dev}
  ]

  @impl Mix.Task
  def run(argv) do
    Guard.ensure_wrapped("--core", argv: argv)

    {opts, _rest} =
      OptionParser.parse!(argv,
        strict: [fail_fast: :boolean, affected: :boolean, base: :string] ++ StepFilter.switches()
      )

    fail_fast? = Keyword.get(opts, :fail_fast, false)
    base = opts[:base]
    {selected, left_out} = StepFilter.filter(@steps, opts)

    timings = Timings.start(argv)
    record = PassRecord.open(base: base)

    if opts[:affected] do
      narrowed = Affected.narrow(selected, base: base, record: record)

      Runner.run(
        narrowed.steps,
        fail_fast?,
        Timings.instrument(timings, narrowed.steps,
          skipped: left_out ++ narrowed.skipped ++ browser_suite(base),
          details: narrowed.details,
          suite_plan: CpuBudget.planner(narrowed.suite),
          rerun_switch: System.get_env(FailedTests.rerun_switch()),
          on_results: &PassRecord.save(record, narrowed.claims, &1, &2)
        )
      )
    else
      if base, do: Mix.raise("--base only applies together with --affected")

      Runner.run(
        selected,
        fail_fast?,
        Timings.instrument(timings, selected,
          skipped: left_out,
          suite_plan: CpuBudget.planner(nil),
          rerun_switch: System.get_env(FailedTests.rerun_switch()),
          on_results: &PassRecord.save(record, PassRecord.full_claims(selected), &1, &2)
        )
      )
    end
  end

  defp browser_suite(base), do: base |> Workspace.changed_files() |> BrowserSuite.not_run()
end
