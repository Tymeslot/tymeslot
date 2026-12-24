defmodule Tymeslot.Integrations.Calendar.RowBatchesTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.RowBatches

  @megabyte 1_000_000

  test "keeps small rows together, however many" do
    rows = for n <- 1..2_000, do: row(n, 10)

    assert [batch] = RowBatches.split(rows)
    assert Enum.sort(uids(batch)) == Enum.sort(uids(rows))
  end

  test "splits rows by what they come to" do
    batches = RowBatches.split(for n <- 1..100, do: row(n, @megabyte))

    assert length(batches) == 4
    assert Enum.all?(batches, &(length(&1) <= 32))
    assert batches |> Enum.flat_map(&uids/1) |> Enum.uniq() |> length() == 100
  end

  test "gives a row larger than a batch one of its own" do
    rows = [row(1, 10), row(2, 40 * @megabyte), row(3, 10)]

    assert rows |> RowBatches.split() |> Enum.map(&uids/1) |> Enum.sort() == [["1"], ["2"], ["3"]]
  end

  test "keeps the last of the rows of one uid, wherever it stands" do
    rows =
      [Map.put(row(0, 10), :summary, "first")] ++
        for(n <- 1..100, do: row(n, @megabyte)) ++
        [Map.put(row(0, 10), :summary, "last")]

    batches = RowBatches.split(rows)

    assert length(batches) > 1
    assert [%{summary: "last"}] = batches |> Enum.concat() |> Enum.filter(&(&1.uid == "0"))
  end

  test "makes no batch of nothing" do
    assert RowBatches.split([]) == []
  end

  defp uids(rows), do: Enum.map(rows, & &1.uid)

  defp row(n, bytes) do
    %{
      uid: to_string(n),
      raw_ical: String.duplicate("x", bytes),
      provider_metadata: %{"number" => n}
    }
  end
end
