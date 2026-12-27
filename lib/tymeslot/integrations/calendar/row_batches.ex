defmodule Tymeslot.Integrations.Calendar.RowBatches do
  @moduledoc """
  Splits the rows of a calendar read into the batches they are written to the
  cache in.

  A row holds all its event says, and a CalDAV row the whole document of its
  resource besides. The occurrences of a series share those in memory, but
  each row is written out in full, so a thousand rows can come to a kilobyte
  each or to megabytes each. A batch is therefore bounded by what its rows
  come to, not by how many they are; `ProviderCalendarEventQueries.upsert_batch/2`
  bounds the number itself.
  """

  @batch_bytes 32_000_000

  @doc """
  The batches of `rows`, attribute maps as `upsert_batch/2` takes them, all of
  one integration. A row larger than a batch is one of its own.

  Of rows with the same `uid` the last is kept, as `upsert_batch/2` keeps it
  within one batch.
  """
  @spec split([map()]) :: [[map()]]
  def split(rows) do
    rows
    |> Enum.reverse()
    |> Enum.uniq_by(& &1.uid)
    |> Enum.chunk_while({[], 0, nil}, &add/2, &last/1)
  end

  defp add(row, {batch, batch_bytes, neighbour}) do
    row_bytes = bytes(row, neighbour)

    if batch != [] and batch_bytes + row_bytes > @batch_bytes,
      do: {:cont, batch, {[row], row_bytes, {row, row_bytes}}},
      else: {:cont, {[row | batch], batch_bytes + row_bytes, {row, row_bytes}}}
  end

  defp last({[], _bytes, _neighbour}), do: {:cont, nil}
  defp last({batch, _bytes, _neighbour}), do: {:cont, batch, nil}

  # The occurrences of a series follow one another and share what they say, so
  # a row that says the same as its neighbour is not measured again.
  defp bytes(row, {neighbour, bytes}) do
    if said(row) == said(neighbour), do: bytes, else: :erlang.external_size(row)
  end

  defp bytes(row, nil), do: :erlang.external_size(row)

  defp said(row), do: {row[:raw_ical], row[:provider_metadata]}
end
