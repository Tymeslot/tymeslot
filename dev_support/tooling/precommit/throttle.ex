defmodule Tymeslot.Precommit.Throttle do
  @moduledoc """
  Tells whether the suite ran with its CPU quota exhausted, so that a
  timing-sensitive failure from such a run is rerun before it is trusted.

  Under a cgroup v2 CPU quota (`cpu.max`: a container's limit, or the slice and
  scope the workspace `mix.sh` starts a run in), the kernel stops every thread
  in the cgroup for the rest of the period, usually 100 ms, once the period's
  quota is spent. A test then sees its process freeze in the middle of an
  operation, and a bound of a few hundred milliseconds (an `assert_receive`, a
  polling helper's deadline) can lapse with nothing wrong in the code. The
  cgroup's `cpu.stat` counts the periods in which it ran (`nr_periods`) and
  those that ran out of quota (`nr_throttled`), so two samples, taken when the
  suite starts and when it finishes, give the share of the run spent like that.

  Every cgroup from the run's own up to the root is sampled, since a quota on
  any of them stops the run, and the worst share is the one reported. Where
  there is no `cpu.stat` (cgroup v1, macOS) or no quota (`nr_periods` does not
  move), there is nothing to report.

  The verdict is evidence for whoever reads the summary. It never changes the
  gate's result.
  """

  # A run throttled in more than this share of its periods spent a noticeable
  # part of its wall clock frozen; below it, the freezes are rare enough that a
  # failure is not explained by them.
  @threshold 0.25

  @type sample :: %{Path.t() => %{periods: non_neg_integer(), throttled: non_neg_integer()}}

  @doc """
  Reads `nr_periods` and `nr_throttled` from the `cpu.stat` of the cgroup this
  VM runs in and of each of its ancestors, keyed by the file read. `root` and
  `proc_cgroup` point at other files, for tests.
  """
  @spec sample(Path.t(), Path.t()) :: sample()
  def sample(root \\ "/sys/fs/cgroup", proc_cgroup \\ "/proc/self/cgroup") do
    for dir <- cgroup_dirs(root, proc_cgroup),
        path = Path.join(dir, "cpu.stat"),
        {:ok, stat} <- [read_stat(path)],
        into: %{},
        do: {path, stat}
  end

  @doc """
  The summary line for the stretch between two samples, or nil when no cgroup
  was throttled in more than #{trunc(@threshold * 100)}% of its periods.
  """
  @spec note(sample(), sample()) :: String.t() | nil
  def note(before, later) do
    case worst_share(before, later) do
      share when is_float(share) and share > @threshold ->
        "the suite ran CPU-throttled in #{round(share * 100)}% of its scheduling periods; " <>
          "rerun a timing-sensitive failure before trusting it"

      _share ->
        nil
    end
  end

  @doc false
  @spec worst_share(sample(), sample()) :: float() | nil
  def worst_share(before, later) do
    shares =
      for {path, %{periods: periods, throttled: throttled}} <- later,
          %{periods: periods_before, throttled: throttled_before} <- [before[path]],
          periods > periods_before,
          do: (throttled - throttled_before) / (periods - periods_before)

    if shares == [], do: nil, else: Enum.max(shares)
  end

  # cgroup v2 lists a single hierarchy, as `0::<path>`.
  defp cgroup_dirs(root, proc_cgroup) do
    with {:ok, content} <- File.read(proc_cgroup),
         [_match, path] <- Regex.run(~r/^0::(\/.*)$/m, content) do
      path
      |> Path.split()
      |> Enum.scan(&Path.join(&2, &1))
      |> Enum.map(&Path.join(root, &1))
    else
      _unavailable -> []
    end
  end

  defp read_stat(path) do
    with {:ok, content} <- File.read(path),
         [_match, periods] <- Regex.run(~r/^nr_periods (\d+)$/m, content),
         [_match, throttled] <- Regex.run(~r/^nr_throttled (\d+)$/m, content) do
      {:ok, %{periods: String.to_integer(periods), throttled: String.to_integer(throttled)}}
    else
      _unavailable -> :error
    end
  end
end
