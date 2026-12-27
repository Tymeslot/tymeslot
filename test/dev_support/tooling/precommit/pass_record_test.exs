defmodule Tymeslot.Precommit.PassRecordTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :tmp_dir

  alias Tymeslot.Precommit.PassRecord
  alias Tymeslot.Test.GitRepo

  @credo {"credo", ~w[credo --strict], :dev}
  @suite {"test", ~w[test --warnings-as-errors], :test}

  setup %{tmp_dir: dir} do
    repo = GitRepo.init!(Path.join(dir, "repo"))
    GitRepo.commit!(repo, %{"lib/a.ex" => "defmodule A, do: nil\n"})

    %{repo: repo, opts: [dir: repo, path: Path.join(dir, "passes")]}
  end

  defp save(opts, step, covers, result, failed_files \\ %{}) do
    {name, _args, _env} = step
    record = PassRecord.open(opts)
    PassRecord.save(record, %{name => PassRecord.claim(step, covers)}, [result], failed_files)
  end

  defp pass(opts, step, covers \\ :all),
    do: save(opts, step, covers, {elem(step, 0), :passed, 0})

  defp covering(opts), do: opts |> PassRecord.open() |> PassRecord.covering()

  test "a pass is found again, with the tree it ran on", ctx do
    assert covering(ctx.opts) == []

    pass(ctx.opts, @credo)

    assert [entry] = covering(ctx.opts)
    assert PassRecord.entry_of?(entry, @credo)
    refute PassRecord.entry_of?(entry, @suite)
    assert %{covers: :all, failed: []} = entry
    assert PassRecord.changed_since(PassRecord.open(ctx.opts), entry) == {:ok, [[]]}
  end

  test "what changed since a pass includes uncommitted and untracked files", ctx do
    pass(ctx.opts, @credo)
    File.write!(Path.join(ctx.repo, "lib/a.ex"), "defmodule A, do: 1\n")
    File.write!(Path.join(ctx.repo, "lib/b.ex"), "defmodule B, do: nil\n")

    record = PassRecord.open(ctx.opts)
    [entry] = PassRecord.covering(record)

    assert PassRecord.changed_since(record, entry) == {:ok, [["lib/a.ex", "lib/b.ex"]]}
  end

  test "a tree git no longer has cannot be compared", ctx do
    pass(ctx.opts, @credo)
    record = PassRecord.open(ctx.opts)
    [entry] = PassRecord.covering(record)
    gone = %{entry | trees: [String.duplicate("a", 40)]}

    assert PassRecord.changed_since(record, gone) == :error
  end

  test "hashing the tree leaves the real index alone", ctx do
    File.write!(Path.join(ctx.repo, "lib/b.ex"), "defmodule B, do: nil\n")
    PassRecord.open(ctx.opts)

    assert GitRepo.git!(ctx.repo, ["ls-files"]) == "lib/a.ex"
  end

  describe "coverage" do
    test "uncommitted work alone does not cover the branch", ctx do
      GitRepo.git!(ctx.repo, ["branch", "base"])
      GitRepo.commit!(ctx.repo, %{"lib/b.ex" => "defmodule B, do: nil\n"})

      pass(ctx.opts, @credo, PassRecord.bases(PassRecord.open(ctx.opts)))

      assert [_entry] = covering(ctx.opts)
      assert covering([base: "base"] ++ ctx.opts) == []
    end

    test "the branch covers uncommitted work and any later base on it", ctx do
      GitRepo.git!(ctx.repo, ["branch", "base"])
      with_base = [base: "base"] ++ ctx.opts
      GitRepo.commit!(ctx.repo, %{"lib/b.ex" => "defmodule B, do: nil\n"})

      pass(ctx.opts, @credo, PassRecord.bases(PassRecord.open(with_base)))

      assert [_entry] = covering(ctx.opts)
      assert [_entry] = covering(with_base)
    end

    test "every repository's base has to be covered", %{tmp_dir: dir} = ctx do
      upstream = GitRepo.init!(Path.join(dir, "upstream"))
      GitRepo.commit!(upstream, %{"lib/u.ex" => "defmodule U, do: nil\n"})
      GitRepo.git!(upstream, ["branch", "base"])
      GitRepo.git!(ctx.repo, ["branch", "base"])
      GitRepo.commit!(upstream, %{"lib/u.ex" => "defmodule U, do: 1\n"})
      opts = [upstream_dir: upstream] ++ ctx.opts

      pass(opts, @credo, PassRecord.bases(PassRecord.open(opts)))

      assert [_entry] = covering(opts)
      assert covering([base: "base"] ++ opts) == []
    end

    test "nothing is recorded for a diff whose base is unknown", ctx do
      pass(ctx.opts, @credo, nil)

      refute File.exists?(ctx.opts[:path])
    end
  end

  describe "failures" do
    test "a failed static step is not recorded, and leaves its earlier pass alone", ctx do
      save(ctx.opts, @credo, :all, {"credo", :failed, 1})
      assert covering(ctx.opts) == []

      pass(ctx.opts, @credo)
      save(ctx.opts, @credo, :all, {"credo", :failed, 1})
      assert [%{failed: []}] = covering(ctx.opts)
    end

    test "a failed suite is recorded with the test files that failed", ctx do
      save(ctx.opts, @suite, :all, {"test", :failed, 2}, %{"test" => ["test/a_test.exs"]})

      assert %{failed: ["test/a_test.exs"], covers: :all} =
               PassRecord.latest(PassRecord.open(ctx.opts), @suite)
    end

    test "a suite that failed for an unknown reason discards what was known of it", ctx do
      pass(ctx.opts, @suite)
      pass(ctx.opts, @credo)
      save(ctx.opts, @suite, :all, {"test", :failed, 3}, %{"test" => :unknown})

      record = PassRecord.open(ctx.opts)
      assert PassRecord.latest(record, @suite) == nil
      assert %{failed: []} = PassRecord.latest(record, @credo)
    end
  end

  test "the registry audits are never recorded, since their answers are not in the tree", ctx do
    for command <- ~w[hex.audit npm.audit], do: pass(ctx.opts, {command, [command], :dev})

    assert covering(ctx.opts) == []
  end

  test "a tree that moved during the run records nothing", ctx do
    record = PassRecord.open(ctx.opts)
    File.write!(Path.join(ctx.repo, "lib/a.ex"), "defmodule A, do: 2\n")

    PassRecord.save(record, PassRecord.full_claims([@credo]), [{"credo", :passed, 0}])

    assert covering(ctx.opts) == []
  end

  test "lines that are not entries are ignored", ctx do
    File.write!(ctx.opts[:path], "0123456789ABCDEF 0123456789ABCDEF\n{\"step\": 1}\n")
    assert covering(ctx.opts) == []

    pass(ctx.opts, @credo)
    assert [_entry] = covering(ctx.opts)
  end

  test "outside a git repository nothing is known or saved", %{opts: opts} do
    # ExUnit's tmp_dir sits inside this repository, so the system one is used.
    dir = Path.join(System.tmp_dir!(), "pass-record-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    opts = Keyword.put(opts, :dir, dir)
    pass(opts, @credo)

    assert covering(opts) == []
    refute File.exists?(opts[:path])
  end
end
