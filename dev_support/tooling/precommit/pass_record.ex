defmodule Tymeslot.Precommit.PassRecord do
  @moduledoc """
  Remembers what each gate step passed on, so that `mix precommit --affected`
  can check what changed since rather than the whole diff again.

  The same work is gated several times: again after each fix of a failed run,
  then before the push (`--base @{u}`) and before the merge (`--base main`).
  Each run records, for every step that passed:

    * **the tree** it ran against. The content of the working tree, not
      `HEAD`: uncommitted and untracked files count, ignored ones do not. It is
      the tree object `git write-tree` would produce if everything were staged,
      built from a copy of the index so the real one is never touched. A
      repository that builds against a path dependency (SaaS against Core)
      records the dependency's tree beside its own.
    * **what the pass covered**: `:all` for a step that ran on the whole
      repository, or the base commits it was diffed from for one narrowed to a
      diff, one commit per tree.

  A failed suite is recorded too, when it is known which test files failed:
  they are listed as owed, and the rest of what the run covered passed.
  `Tymeslot.Precommit.StartingPoint` decides what a later run makes of this.

  ## When a record counts

  A pass covers a diff when the commits it was diffed from are the ones asked
  about, or ancestors of them. `--affected` without a base therefore vouches
  for uncommitted work alone, and never satisfies a later `--base main`. A step
  whose own command changed has another identity, and one recorded under other
  Elixir and OTP versions is ignored.

  The full gate records what passes but never reads the record: asking for it
  means asking for everything to run. `hex.audit` and `npm.audit` are never
  recorded, since their answers come from the live registries, not the tree. A
  run whose tree moved while it ran records nothing, since its results may
  describe neither tree. A suite that failed for a reason other than failing
  tests (a warning, a killed partition) discards what was recorded of it, since
  nothing says which part of it to run again.

  The record lives in `_build/precommit_passes`, per checkout, one JSON object
  per line, and keeps the last 500. The trees are unreferenced objects, which
  git prunes in time; `changed_since/2` says so when one is gone.
  """

  alias Mix.Project
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.TestAffected.Workspace

  @typedoc "The whole repository, the base commits of a diff, or unknown."
  @type coverage :: :all | [String.t()] | nil

  @type entry :: %{
          step: String.t(),
          trees: [String.t()],
          covers: coverage(),
          failed: [String.t()],
          migrations?: boolean(),
          at: DateTime.t()
        }

  @typedoc """
  What a step's result will vouch for: `migrations?` says whether the suite
  included the tests tagged `migrations`.
  """
  @type claim :: %{
          step: String.t(),
          command: String.t(),
          suite?: boolean(),
          covers: coverage(),
          migrations?: boolean()
        }

  @type t :: %{
          path: Path.t(),
          toolchain: String.t(),
          dirs: [Path.t()],
          trees: [String.t()] | nil,
          bases: [String.t()] | nil,
          entries: [entry()]
        }

  @limit 500
  @fields ~w[step toolchain trees covers failed migrations at]
  @never_recorded ~w[hex.audit npm.audit]

  @doc """
  Opens the record for the repository in the current directory. A tree that
  cannot be hashed (no git, say) yields a record that is empty and saves
  nothing.

  ## Options

    * `:base` - the base this run's diff is taken from, as for
      `Tymeslot.TestAffected.Workspace.changed_files/2`.
    * `:upstream_dir` - the checkout of the path dependency this repository
      builds against, whose tree is recorded beside its own.
    * `:dir` - the repository, by default the current directory.
    * `:path` - the record file, by default `_build/precommit_passes`.
  """
  @spec open(keyword()) :: t()
  def open(opts \\ []) do
    dirs = Enum.reject([Keyword.get(opts, :dir, "."), opts[:upstream_dir]], &is_nil/1)
    path = Keyword.get_lazy(opts, :path, &default_path/0)
    trees = all_or_nil(dirs, &tree/1)
    toolchain = "#{System.version()}:#{System.otp_release()}"

    %{
      path: path,
      toolchain: toolchain,
      dirs: dirs,
      trees: trees,
      bases: all_or_nil(dirs, &Workspace.base_commit(opts[:base], &1)),
      entries: if(trees, do: entries(path, toolchain, length(dirs)), else: [])
    }
  end

  defp default_path, do: Path.join(Path.dirname(Project.build_path()), "precommit_passes")

  @doc "The commits this run's diff is taken from, which is what a step narrowed to it covers."
  @spec bases(t()) :: coverage()
  def bases(record), do: record.bases

  @doc """
  The entries, newest first, whose coverage takes in the diff this run was
  asked about.
  """
  @spec covering(t()) :: [entry()]
  def covering(record) do
    covering =
      record.entries
      |> Enum.map(& &1.covers)
      |> Enum.uniq()
      |> Enum.filter(&covers?(&1, record))
      |> MapSet.new()

    Enum.filter(record.entries, &MapSet.member?(covering, &1.covers))
  end

  defp covers?(:all, _record), do: true
  defp covers?(_commits, %{bases: nil}), do: false

  defp covers?(commits, %{bases: bases, dirs: dirs}) do
    [commits, bases, dirs]
    |> Enum.zip()
    |> Enum.all?(fn {commit, base, dir} -> Workspace.ancestor?(commit, base, dir) end)
  end

  @doc "The newest entry of `step`, whatever it covered, or nil."
  @spec latest(t(), Runner.step()) :: entry() | nil
  def latest(record, step), do: Enum.find(record.entries, &entry_of?(&1, step))

  @doc "Whether `entry` is a run of `step`, as the gate declares it."
  @spec entry_of?(entry(), Runner.step()) :: boolean()
  def entry_of?(entry, step), do: entry.step == step_id(step)

  @doc """
  The paths that changed between `entry`'s trees and this run's, for each
  directory of the record, or `:error` when one of the trees is gone.
  """
  @spec changed_since(t(), entry()) :: {:ok, [[String.t()]]} | :error
  def changed_since(record, entry) do
    changed =
      [entry.trees, record.trees, record.dirs]
      |> Enum.zip()
      |> all_or_nil(fn {old, new, dir} -> Workspace.changed_between(old, new, dir) end)

    if changed, do: {:ok, changed}, else: :error
  end

  @doc """
  What a result of `step`, as the gate declares it, vouches for, given what the
  run covers. `migrations?` is whether the suite includes the migration tests.
  """
  @spec claim(Runner.step(), coverage(), boolean()) :: claim()
  def claim({_name, [command | _args], _env} = step, covers, migrations? \\ false) do
    %{
      step: step_id(step),
      command: command,
      suite?: Runner.suite?(step),
      covers: covers,
      migrations?: migrations?
    }
  end

  @doc "The claims of a run of `steps` that is not narrowed, by step name."
  @spec full_claims([Runner.step()]) :: %{String.t() => claim()}
  def full_claims(steps),
    do: Map.new(steps, fn {name, _args, _env} = step -> {name, claim(step, :all)} end)

  @doc """
  Records what `results` say of the steps in `claims`, unless the tree moved
  since `open/1`. `failed_files` maps a failed suite to its failed test files,
  or to `:unknown`, as `Tymeslot.Precommit.Runner` reports them.
  """
  @spec save(t(), %{String.t() => claim()}, [Runner.result()], %{
          String.t() => [String.t()] | :unknown
        }) :: :ok
  def save(record, claims, results, failed_files \\ %{})

  def save(%{trees: nil}, _claims, _results, _failed_files), do: :ok

  def save(record, claims, results, failed_files) do
    outcomes =
      for {name, status, _code} <- results,
          claim = claims[name],
          outcome = outcome(status, claim, Map.get(failed_files, name, :unknown)),
          do: outcome

    if outcomes != [] and all_or_nil(record.dirs, &tree/1) == record.trees do
      write(record, outcomes)
    end

    :ok
  end

  defp outcome(:failed, %{suite?: true} = claim, :unknown), do: {:forget, claim.step}
  defp outcome(_status, %{covers: nil}, _failed), do: nil

  defp outcome(:passed, %{command: command} = claim, _failed)
       when command not in @never_recorded,
       do: {:record, claim, []}

  defp outcome(:failed, %{suite?: true} = claim, [_file | _rest] = files),
    do: {:record, claim, files}

  defp outcome(_status, _claim, _failed), do: nil

  defp write(record, outcomes) do
    forgotten = for {:forget, step} <- outcomes, do: step
    at = DateTime.to_iso8601(DateTime.utc_now())

    added =
      for {:record, claim, failed} <- outcomes do
        %{
          "step" => claim.step,
          "toolchain" => record.toolchain,
          "trees" => record.trees,
          "covers" => if(claim.covers == :all, do: "all", else: claim.covers),
          "failed" => failed,
          "migrations" => claim.migrations?,
          "at" => at
        }
      end

    kept = Enum.reject(read(record.path), &(&1["step"] in forgotten))
    lines = Enum.map(Enum.take(kept ++ added, -@limit), &[JSON.encode!(&1), "\n"])

    File.mkdir_p!(Path.dirname(record.path))
    File.write!(record.path, lines)
  end

  defp step_id(step),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(step)) |> Base.encode16() |> binary_part(0, 16)

  defp entries(path, toolchain, count) do
    for %{"toolchain" => ^toolchain, "trees" => trees} = line <- Enum.reverse(read(path)),
        length(trees) == count,
        {:ok, at, _offset} <- [DateTime.from_iso8601(line["at"])] do
      %{
        step: line["step"],
        trees: trees,
        covers: if(line["covers"] == "all", do: :all, else: line["covers"]),
        failed: line["failed"],
        migrations?: line["migrations"],
        at: at
      }
    end
  end

  # A line that is not one of this module's entries is dropped.
  defp read(path) do
    case File.read(path) do
      {:ok, content} -> content |> String.split("\n", trim: true) |> Enum.flat_map(&decode/1)
      {:error, _reason} -> []
    end
  end

  defp decode(line) do
    case JSON.decode(line) do
      {:ok, entry} when is_map(entry) ->
        if Enum.all?(@fields, &is_map_key(entry, &1)), do: [entry], else: []

      _not_an_entry ->
        []
    end
  end

  defp all_or_nil(items, fun) do
    results = Enum.map(items, fun)
    if Enum.all?(results), do: results
  end

  # The tree `git write-tree` would give with every change staged, built in a
  # copy of the index so the real one and the staging area are left alone.
  defp tree(dir) do
    tmp = Path.join(System.tmp_dir!(), "precommit-index-#{System.unique_integer([:positive])}")

    try do
      with {index, 0} <- git(dir, ["rev-parse", "--git-path", "index"], nil),
           :ok <- copy_index(Path.expand(String.trim(index), dir), tmp),
           {_out, 0} <- git(dir, ["add", "--all"], tmp),
           {tree, 0} <- git(dir, ["write-tree"], tmp) do
        String.trim(tree)
      else
        _failure -> nil
      end
    after
      File.rm(tmp)
    end
  end

  defp copy_index(index, tmp) do
    if File.exists?(index), do: File.cp(index, tmp), else: :ok
  end

  defp git(dir, args, index_file) do
    env = if index_file, do: [{"GIT_INDEX_FILE", index_file}], else: []
    System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
  rescue
    ErlangError -> {"", 1}
  end
end
