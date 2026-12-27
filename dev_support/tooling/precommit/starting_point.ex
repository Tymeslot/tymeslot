defmodule Tymeslot.Precommit.StartingPoint do
  @moduledoc """
  Where each step of `mix precommit --affected` measures its diff from: the
  base the run was given, or the step's last run, when that run covered the same
  diff (see `Tymeslot.Precommit.PassRecord`).

  A gate that failed is run again after a small fix. All but one of its steps
  passed on nearly the same tree, so each is measured from the tree it passed
  on, and `Tymeslot.Precommit.Affected` applies its rules to that shorter diff.
  Its rules decide what the diff reaches either way, so a fix that widens the
  selection (`mix.exs`, `config/`, test support) widens it from here too.

  ## The suite

  The test files that failed in the suite's last run are owed: they are run
  whatever changed, and whether or not that run's coverage counts for this one.
  A test that passed when the gate reran it alone still failed, and is owed.

  A record of a suite run without the migration tests does not count when the
  requested diff changes a migration, which calls for them.

  ## Falling back

  A step without a usable record starts from the base. So does one whose last
  run lies further away than the base does, which is what a merge of a long
  `main` into a short branch looks like, and one whose recorded tree git has
  pruned.
  """

  alias Tymeslot.Precommit.PassRecord
  alias Tymeslot.Precommit.Runner
  alias Tymeslot.TestAffected.Selection

  @typedoc """
  `changed` and `upstream` are the paths to check, here and in the path
  dependency; `since` is the run they are measured from, nil for the base;
  `covers` is what passing on them vouches for. `failed` are the test files
  owed, and `migrations?` whether the suite's record includes the migration
  tests, which owed files may be among.
  """
  @type t :: %{
          changed: [String.t()],
          upstream: [String.t()],
          since: PassRecord.entry() | nil,
          covers: PassRecord.coverage(),
          failed: [String.t()],
          migrations?: boolean()
        }

  @doc """
  The starting point of each of `steps`, by name, given the requested diff:
  `{changed, upstream}`, as measured from the base. Without a `record`, every
  step starts from the base.
  """
  @spec all(PassRecord.t() | nil, [Runner.step()], {[String.t()], [String.t()]}) ::
          %{String.t() => t()}
  def all(nil, steps, diff),
    do: Map.new(steps, fn {name, _args, _env} -> {name, from_base(diff, nil)} end)

  def all(record, steps, {changed, _upstream} = diff) do
    covering = PassRecord.covering(record)
    migration? = Enum.any?(changed, &match?({:migrations, _path}, Selection.classify(&1)))

    {starts, _diffs} =
      Enum.map_reduce(steps, %{}, fn {name, _args, _env} = step, diffs ->
        entry =
          Enum.find(covering, fn entry ->
            PassRecord.entry_of?(entry, step) and
              (entry.migrations? or not (migration? and Runner.suite?(step)))
          end)

        {since, diffs} = diff_since(record, entry, diffs)
        start = nearer(entry, since, from_base(diff, PassRecord.bases(record)))
        {{name, owe(start, entry, PassRecord.latest(record, step), record)}, diffs}
      end)

    Map.new(starts)
  end

  defp from_base({changed, upstream}, covers) do
    %{
      changed: changed,
      upstream: upstream,
      since: nil,
      covers: covers,
      failed: [],
      migrations?: false
    }
  end

  # Most steps of a run were recorded on the same trees, so each pair of trees
  # is compared once.
  defp diff_since(_record, nil, diffs), do: {:error, diffs}

  defp diff_since(record, entry, diffs) do
    diffs =
      Map.put_new_lazy(diffs, entry.trees, fn -> PassRecord.changed_since(record, entry) end)

    {diffs[entry.trees], diffs}
  end

  defp nearer(entry, {:ok, [changed | upstream]}, base) do
    upstream = List.flatten(upstream)

    if length(changed) + length(upstream) <= length(base.changed) + length(base.upstream) do
      %{
        base
        | changed: changed,
          upstream: upstream,
          since: entry,
          covers: entry.covers,
          migrations?: entry.migrations?
      }
    else
      base
    end
  end

  defp nearer(_entry, :error, base), do: base

  # The latest run's failures are owed even when its coverage does not count
  # here, and so are those of the run being measured from.
  defp owe(start, entry, latest, record) do
    runs = [entry, latest] |> Enum.reject(&is_nil/1) |> Enum.filter(&(&1.failed != []))

    failed =
      runs
      |> Enum.flat_map(& &1.failed)
      |> Enum.uniq()
      |> Enum.filter(&File.regular?(Path.join(hd(record.dirs), &1)))

    %{
      start
      | failed: failed,
        migrations?: start.migrations? or (failed != [] and Enum.any?(runs, & &1.migrations?))
    }
  end

  @doc """
  `reason`, why `Tymeslot.Precommit.Affected` left a step out, as the summary
  gives it for a step measured from `start`.
  """
  @spec skip_reason(t(), String.t()) :: String.t()
  def skip_reason(%{since: nil}, reason), do: reason

  def skip_reason(%{changed: [], upstream: []}, _reason), do: "passed on this tree already"
  def skip_reason(%{since: entry}, reason), do: "#{reason} since #{run_at(entry)}"

  @doc """
  What a narrowed step was measured from, for the summary, or nil when that is
  the base alone.
  """
  @spec describe(t()) :: String.t() | nil
  def describe(%{since: nil, failed: []}), do: nil
  def describe(%{since: nil, failed: failed}), do: "plus #{length(failed)} that failed last time"

  def describe(%{since: entry, failed: []}), do: "changed since #{run_at(entry)}"

  def describe(%{since: entry, changed: [], upstream: []}), do: "failed in #{run_at(entry)}"

  def describe(%{since: entry, failed: failed}),
    do: "changed since #{run_at(entry)}, plus #{length(failed)} that failed"

  defp run_at(%{failed: failed, at: at}) do
    noun = if failed == [], do: "pass", else: "run"
    "the #{noun} at #{local_time(at)}"
  end

  defp local_time(at) do
    local = to_local(at)
    today = to_local(DateTime.utc_now())

    format =
      if NaiveDateTime.to_date(local) == NaiveDateTime.to_date(today),
        do: "%H:%M",
        else: "%H:%M on %-d %b"

    Calendar.strftime(local, format)
  end

  defp to_local(at) do
    at
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
  end
end
