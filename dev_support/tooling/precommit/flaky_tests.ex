defmodule Tymeslot.Precommit.FlakyTests do
  @recurring_from 3

  @moduledoc """
  A ledger of the tests that failed in the gate's suite and then passed when
  they were rerun alone (see `Tymeslot.Precommit.FailedTests`), one JSON line
  per test and run, so that a test failing now and then under load shows as one
  that keeps coming back.

  The file is `precommit_flaky_tests.jsonl` beside the gate's timings, shared
  like them by every checkout on the machine and turned off with them (see
  `Tymeslot.Precommit.Timings`). A line holds `at`, `repo`, `checkout`, `test`,
  `module`, `file` (relative to the repository) and `partition`, the number of
  the suite partition the test failed in.

  A test the ledger holds #{@recurring_from} times or more is reported in the
  summary of each run it fails in again, with the date it was first recorded.
  Only the tests of the run at hand are: one since repaired stays in the
  ledger and is never mentioned again.
  """

  alias Mix.Project
  alias Tymeslot.Precommit.FailedTests

  @file_name "precommit_flaky_tests.jsonl"

  @doc "The ledger beside the timings file `timings`."
  @spec path(Path.t()) :: Path.t()
  def path(timings), do: timings |> Path.dirname() |> Path.join(@file_name)

  @doc """
  Appends `tests` to the ledger at `path` and returns the summary's lines on
  those that keep coming back. `partitions` says which partition each test
  failed in. A ledger that cannot be written becomes a line of its own; a nil
  `path` records nothing.
  """
  @spec record(
          [{FailedTests.test_id(), Path.t()}],
          %{FailedTests.test_id() => pos_integer()},
          Path.t() | nil
        ) :: [String.t()]
  def record([], _partitions, _path), do: []
  def record(_tests, _partitions, nil), do: []

  def record(tests, partitions, path) do
    entries = Enum.map(tests, &entry(&1, partitions))

    File.mkdir_p!(Path.dirname(path))
    # One write, so gates finishing at the same moment cannot interleave.
    File.write!(path, Enum.map(entries, &[JSON.encode!(&1), "\n"]), [:append])

    recorded = path |> read() |> Enum.group_by(&identity/1)
    Enum.flat_map(entries, &recurring(&1, recorded[identity(&1)]))
  rescue
    error in File.Error -> ["flaky tests not recorded: #{Exception.message(error)}"]
  end

  defp entry({{module, name} = id, file}, partitions) do
    %{
      "at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
      "repo" => to_string(Project.config()[:app]),
      "checkout" => File.cwd!(),
      "test" => to_string(name),
      "module" => inspect(module),
      "file" => Path.relative_to_cwd(file),
      "partition" => partitions[id]
    }
  end

  # Not the file: a test keeps its record when its file is renamed.
  defp identity(entry), do: Map.take(entry, ~w[repo module test])

  # A line cut short, by a full disk or a killed gate, is passed over.
  defp read(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case JSON.decode(line) do
        {:ok, %{"at" => _at} = entry} -> [entry]
        _unreadable -> []
      end
    end)
  end

  defp recurring(entry, times) when length(times) >= @recurring_from do
    since = times |> Enum.map(& &1["at"]) |> Enum.min() |> String.slice(0, 10)

    [
      "keeps failing only under load, #{length(times)} times since #{since}: " <>
        "#{entry["test"]} (#{entry["module"]}, #{entry["file"]})"
    ]
  end

  defp recurring(_entry, _times), do: []
end
