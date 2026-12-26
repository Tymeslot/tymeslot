defmodule Tymeslot.Precommit.StartingPointTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :tmp_dir

  alias Tymeslot.Precommit.Affected
  alias Tymeslot.Precommit.PassRecord
  alias Tymeslot.Precommit.StartingPoint
  alias Tymeslot.Test.GitRepo
  alias Tymeslot.TestAffected.Workspace

  @credo {"credo", ~w[credo --strict], :dev}
  @compile_step {"compile", ~w[compile --warnings-as-errors], :dev}
  @sobelow {"sobelow", ~w[sobelow], :dev}
  @dialyzer_step {"dialyzer", ~w[dialyzer.incremental], :dev}
  @suite {"test", ~w[test --warnings-as-errors], :test}
  @steps [@compile_step, @credo, @sobelow, @suite, @dialyzer_step]

  @domains ~w[auth billing calendar polls]

  # A branch off `base` that changed two domains, each with a module and its
  # mirror test, in a suite large enough not to be taken whole.
  setup %{tmp_dir: dir} do
    repo = GitRepo.init!(Path.join(dir, "repo"))

    GitRepo.commit!(
      repo,
      Map.new(
        for domain <- @domains,
            file <- [lib_of(domain), test_of(domain), "test/#{domain}/more_test.exs"],
            do: {file, "# #{file}\n"}
      )
    )

    GitRepo.git!(repo, ["branch", "base"])
    GitRepo.commit!(repo, %{lib_of("auth") => "# changed\n", lib_of("billing") => "# changed\n"})

    %{repo: repo, opts: [base: "base", dir: repo, path: Path.join(dir, "passes")]}
  end

  defp lib_of(domain), do: "lib/#{domain}/core.ex"
  defp test_of(domain), do: "test/#{domain}/core_test.exs"

  defp index(repo) do
    files = Path.wildcard(Path.join(repo, "test/**/*_test.exs"))
    sources = Map.new(files, &{Path.relative_to(&1, repo), File.read!(&1)})

    %{
      test_files: sources |> Map.keys() |> MapSet.new(),
      tags: %{},
      domain_tags: MapSet.new(),
      sources: sources,
      config: %{}
    }
  end

  # What `mix precommit --affected` does, on the test's own repository.
  defp narrow(opts, steps \\ @steps) do
    repo = opts[:dir]
    record = PassRecord.open(opts)
    changed = Workspace.changed_files(opts[:base], repo)
    starts = StartingPoint.all(record, steps, {changed, []})

    lint = MapSet.new(for domain <- @domains, file <- [lib_of(domain), test_of(domain)], do: file)

    {record,
     Affected.select_from(steps, starts, index(repo),
       lint_inputs: %{"format" => lint, "credo" => lint}
     )}
  end

  # Runs the narrowed gate: every step passes but those `failures` names, whose
  # value is the failed test files.
  defp gate(opts, failures \\ %{}) do
    {record, narrowed} = narrow(opts)

    results =
      for {name, _args, _env} <- narrowed.steps do
        if Map.has_key?(failures, name), do: {name, :failed, 2}, else: {name, :passed, 0}
      end

    PassRecord.save(record, narrowed.claims, results, failures)
    narrowed
  end

  defp args(narrowed, step) do
    {name, declared, _env} = step

    Enum.find_value(narrowed.steps, fn
      {^name, args, _step_env} -> args -- declared
      _other -> nil
    end)
  end

  test "without a record, every step is measured from the base", ctx do
    {_record, narrowed} = narrow(ctx.opts)

    assert args(narrowed, @credo) == [lib_of("auth"), lib_of("billing")]
    assert args(narrowed, @suite) == [test_of("auth"), test_of("billing")]
    assert narrowed.details == %{}
  end

  test "a run on a tree every step passed on runs nothing", ctx do
    gate(ctx.opts)
    {_record, narrowed} = narrow(ctx.opts)

    assert narrowed.steps == []

    assert {"compile", "passed on this tree already"} in narrowed.skipped
    assert {"test", "passed on this tree already"} in narrowed.skipped
    # Never run under `--affected`, so nothing passed.
    assert {"dialyzer", "too slow for a targeted run; the full gate and CI run it"} in narrowed.skipped
  end

  test "after a fix, passed steps check what the fix changed and the suite adds what failed",
       ctx do
    gate(ctx.opts, %{"test" => [test_of("billing")]})
    GitRepo.write!(ctx.repo, %{lib_of("polls") => "# fixed\n"})

    {_record, narrowed} = narrow(ctx.opts)

    assert args(narrowed, @credo) == [lib_of("polls")]
    assert args(narrowed, @suite) == [test_of("billing"), test_of("polls")]
    assert args(narrowed, @compile_step) == []

    assert narrowed.details["credo"] =~ ~r/^1 file \(changed since the pass at \d\d:\d\d\)$/

    assert narrowed.details["test"] =~
             ~r/^2 test files \(changed since the run at \d\d:\d\d, plus 1 that failed\)$/

    assert Map.new(narrowed.skipped)["sobelow"] =~
             ~r/^no web, config, auth or upload code changed since the pass at \d\d:\d\d$/
  end

  test "a failed suite on an unchanged tree runs only the files that failed", ctx do
    gate(ctx.opts, %{"test" => [test_of("billing")]})
    {_record, narrowed} = narrow(ctx.opts)

    assert narrowed.steps == [
             {"test", ~w[test --warnings-as-errors] ++ [test_of("billing")], :test}
           ]

    assert narrowed.details["test"] =~ "1 test file (failed in the run at"
  end

  test "a suite is closed once the fix and the failed files have passed", ctx do
    gate(ctx.opts, %{"test" => [test_of("billing")]})
    GitRepo.write!(ctx.repo, %{lib_of("auth") => "# fixed\n"})
    gate(ctx.opts)

    # Committing the fix moves neither the tree nor the base.
    GitRepo.commit!(ctx.repo, %{})
    {_record, narrowed} = narrow(ctx.opts)

    assert narrowed.steps == []
  end

  test "a step that failed is measured from where it last passed", ctx do
    gate(ctx.opts, %{"credo" => :unknown})
    GitRepo.write!(ctx.repo, %{lib_of("polls") => "# fixed\n"})
    {_record, narrowed} = narrow(ctx.opts)

    assert args(narrowed, @credo) == [lib_of("auth"), lib_of("billing"), lib_of("polls")]
    assert args(narrowed, @suite) == [test_of("polls")]
  end

  test "a pass over uncommitted work does not count for the branch", ctx do
    GitRepo.write!(ctx.repo, %{lib_of("polls") => "# changed\n"})
    uncommitted = Keyword.delete(ctx.opts, :base)

    assert args(gate(uncommitted), @suite) == [test_of("polls")]

    {_record, narrowed} = narrow(ctx.opts)
    assert args(narrowed, @credo) == [lib_of("auth"), lib_of("billing"), lib_of("polls")]
    # Three of four domains is past the share at which the suite is run whole.
    assert narrowed.suite.scope == :selection
    assert args(narrowed, @suite) == [test_of("auth"), test_of("billing"), test_of("polls")]
  end

  test "a file owed by a run that covered less is still added", ctx do
    gate(Keyword.delete(ctx.opts, :base))
    GitRepo.write!(ctx.repo, %{lib_of("polls") => "# changed\n"})
    gate(Keyword.delete(ctx.opts, :base), %{"test" => [test_of("calendar")]})

    {_record, narrowed} = narrow(ctx.opts)

    assert test_of("calendar") in args(narrowed, @suite)
    assert test_of("auth") in args(narrowed, @suite)
  end

  test "an owed file that was deleted since is dropped", ctx do
    gate(ctx.opts, %{"test" => [test_of("billing")]})
    File.rm!(Path.join(ctx.repo, test_of("billing")))

    {_record, narrowed} = narrow(ctx.opts)

    refute args(narrowed, @suite)
  end

  test "a fix that widens the selection widens it from the recorded tree too", ctx do
    gate(ctx.opts)
    GitRepo.write!(ctx.repo, %{"mix.exs" => "# changed\n"})

    {_record, narrowed} = narrow(ctx.opts)

    assert narrowed.suite.scope == :full_suite
    assert args(narrowed, @suite) == []
    assert args(narrowed, @credo) == []
    assert narrowed.details["test"] =~ "full suite (changed since the pass at"
  end

  test "a whole pass covers any base", ctx do
    record = PassRecord.open(dir: ctx.repo, path: ctx.opts[:path])
    results = for {name, _args, _env} <- @steps, do: {name, :passed, 0}
    PassRecord.save(record, PassRecord.full_claims(@steps), results)

    {_record, narrowed} = narrow(ctx.opts)

    assert narrowed.steps == []
    assert {"dialyzer", "passed on this tree already"} in narrowed.skipped
  end

  test "a suite without the migration tests does not count once a migration changed", ctx do
    GitRepo.commit!(ctx.repo, %{"priv/repo/migrations/1_a.exs" => "# new\n"})
    record = PassRecord.open(ctx.opts)
    PassRecord.save(record, PassRecord.full_claims([@suite]), [{"test", :passed, 0}])

    {_record, narrowed} = narrow(ctx.opts)
    assert args(narrowed, @suite) == ["--include", "migrations"]

    # With them, it does; and a migration test it owes is run as one.
    gate(ctx.opts, %{"test" => [test_of("polls")]})
    {_record, narrowed} = narrow(ctx.opts)
    assert args(narrowed, @suite) == ["--include", "migrations", test_of("polls")]
  end

  test "a changed migration test is run as one, beside files that failed without it", ctx do
    gate(ctx.opts, %{"test" => [test_of("billing")]})
    GitRepo.write!(ctx.repo, %{test_of("polls") => "  @moduletag :migrations\n"})

    assert args(gate(ctx.opts), @suite) ==
             ["--include", "migrations", test_of("billing"), test_of("polls")]

    # That run counts for it.
    {_record, narrowed} = narrow(ctx.opts)
    refute args(narrowed, @suite)
  end

  test "a run further away than the base is not measured from", ctx do
    gate(ctx.opts)
    GitRepo.git!(ctx.repo, ["checkout", "--quiet", "-b", "trunk", "base"])

    GitRepo.commit!(
      ctx.repo,
      Map.new(1..5, &{"lib/polls/extra_#{&1}.ex", "# new\n"})
    )

    GitRepo.git!(ctx.repo, ["checkout", "--quiet", "-"])
    GitRepo.git!(ctx.repo, ["merge", "--quiet", "--no-edit", "trunk"])

    {_record, narrowed} = narrow(Keyword.put(ctx.opts, :base, "trunk"))

    assert args(narrowed, @credo) == [lib_of("auth"), lib_of("billing")]
    assert narrowed.details == %{}
  end

  test "a recorded tree git has pruned falls back to the base", ctx do
    gate(ctx.opts)
    path = ctx.opts[:path]
    [tree] = PassRecord.open(ctx.opts).trees
    File.write!(path, String.replace(File.read!(path), tree, String.duplicate("a", 40)))

    {_record, narrowed} = narrow(ctx.opts)

    assert args(narrowed, @credo) == [lib_of("auth"), lib_of("billing")]
    assert args(narrowed, @suite) == [test_of("auth"), test_of("billing")]
  end

  test "changes in the path dependency are measured from its recorded tree",
       %{tmp_dir: dir} = ctx do
    upstream = GitRepo.init!(Path.join(dir, "upstream"))
    GitRepo.commit!(upstream, %{"lib/a.ex" => "# a\n", "lib/b.ex" => "# b\n"})
    GitRepo.git!(upstream, ["branch", "base"])
    GitRepo.commit!(upstream, %{"lib/a.ex" => "# changed\n"})

    opts = [upstream_dir: upstream] ++ ctx.opts
    record = PassRecord.open(opts)
    PassRecord.save(record, PassRecord.full_claims([@compile_step]), [{"compile", :passed, 0}])
    GitRepo.write!(upstream, %{"lib/b.ex" => "# changed\n"})

    starts =
      StartingPoint.all(
        PassRecord.open(opts),
        [@compile_step, @credo],
        {[lib_of("auth"), lib_of("billing")], ["lib/a.ex", "lib/b.ex"]}
      )

    assert %{changed: [], upstream: ["lib/b.ex"]} = starts["compile"]
    assert %{upstream: ["lib/a.ex", "lib/b.ex"], since: nil} = starts["credo"]
  end
end
