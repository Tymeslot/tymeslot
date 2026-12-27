defmodule Tymeslot.Media.VideoMetadata.Mp4.SampleTable do
  @moduledoc """
  Finds where in the file an MP4 track's samples are, from its sample table.

  Samples are stored in chunks, each a contiguous run of bytes. Three tables
  in the track's `stbl` box place them:

    * `stco` or `co64`: the offset of each chunk, in 32 or 64 bits;
    * `stsc`: how many samples a chunk holds, one entry for each run of
      chunks holding the same number;
    * `stsz` or `stz2`: the size of each sample, one for all of them or a
      list, whose entries in `stz2` take 4, 8 or 16 bits.

  The tables are taken whole into memory, as the binaries they are. Every
  entry is counted against `Tymeslot.Media.VideoMetadata.Walk` before it is
  read, which bounds that to some 20 MB. Tables that do not agree with each
  other are `:malformed`. The offsets they give are returned as the file
  states them, and are the caller's to check.
  """

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Mp4.Box
  alias Tymeslot.Media.VideoMetadata.Walk

  @tables ~w(stco co64 stsc stsz stz2)

  @enforce_keys [:offset_bits, :offsets, :runs, :sizes]
  defstruct [:offset_bits, :offsets, :runs, :sizes]

  # `sizes` is how many samples are left, and the size of each: a number, or
  # the entries left of the table and the bits each takes.
  @opaque t :: %__MODULE__{
            offset_bits: 32 | 64,
            offsets: binary(),
            runs: binary(),
            sizes: {non_neg_integer(), non_neg_integer() | {4 | 8 | 16 | 32, bitstring()}}
          }

  @typedoc "The bytes one chunk takes: where it starts, and where it ends."
  @type chunk :: {non_neg_integer(), non_neg_integer()}

  @doc """
  Loads the sample table from a track's `minf` box. A track without one
  describes no samples.
  """
  @spec load(VideoMetadata.reader(), Box.t() | nil, Walk.t()) ::
          {:ok, t(), Walk.t()} | {:error, :malformed | :too_many_elements | term()}
  def load(_read, nil, walk), do: {:ok, empty(), walk}

  def load(read, minf, walk) do
    case Box.children(read, minf, ["stbl"], walk) do
      {:ok, %{"stbl" => stbl}, walk} -> load_tables(read, stbl, walk)
      {:ok, _none, walk} -> {:ok, empty(), walk}
      {:error, reason} -> {:error, reason}
    end
  end

  defp empty, do: %__MODULE__{offset_bits: 32, offsets: "", runs: "", sizes: {0, 0}}

  defp load_tables(read, stbl, walk) do
    with {:ok, boxes, walk} <- Box.children(read, stbl, @tables, walk),
         {:ok, offset_bits, offsets, walk} <- offsets(read, boxes, walk),
         {:ok, runs, walk} <- runs(read, boxes, walk),
         {:ok, sizes, walk} <- sizes(read, boxes, walk) do
      {:ok, %__MODULE__{offset_bits: offset_bits, offsets: offsets, runs: runs, sizes: sizes},
       walk}
    end
  end

  defp offsets(_read, %{"stco" => _stco, "co64" => _co64}, _walk), do: {:error, :malformed}
  defp offsets(read, %{"stco" => box}, walk), do: offsets(read, box, 32, walk)
  defp offsets(read, %{"co64" => box}, walk), do: offsets(read, box, 64, walk)
  defp offsets(_read, _boxes, _walk), do: {:error, :malformed}

  defp offsets(read, box, bits, walk) do
    with {:ok, count} <- entry_count(read, box),
         {:ok, entries, walk} <- entries(read, box, 8, count, bits, walk) do
      {:ok, bits, entries, walk}
    end
  end

  # Each entry: the first chunk of the run, the samples in each of its chunks,
  # and which sample description they use.
  defp runs(read, %{"stsc" => box}, walk) do
    with {:ok, count} <- entry_count(read, box),
         do: entries(read, box, 8, count, 96, walk)
  end

  defp runs(_read, _boxes, _walk), do: {:error, :malformed}

  # How many entries an `stco`, `co64` or `stsc` box states it has.
  defp entry_count(read, box) do
    with {:ok, contents} <- Box.contents(read, box, 0, 8) do
      <<_version_flags::32, count::32>> = contents
      {:ok, count}
    end
  end

  defp sizes(_read, %{"stsz" => _stsz, "stz2" => _stz2}, _walk), do: {:error, :malformed}

  defp sizes(read, %{"stsz" => box}, walk) do
    case Box.contents(read, box, 0, 12) do
      {:ok, <<_version_flags::32, 0::32, count::32>>} -> size_entries(read, box, count, 32, walk)
      {:ok, <<_version_flags::32, size::32, count::32>>} -> {:ok, {count, size}, walk}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sizes(read, %{"stz2" => box}, walk) do
    case Box.contents(read, box, 0, 12) do
      {:ok, <<_version_flags::32, _reserved::24, bits, count::32>>} when bits in [4, 8, 16] ->
        size_entries(read, box, count, bits, walk)

      {:ok, _other} ->
        {:error, :malformed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp sizes(_read, _boxes, _walk), do: {:error, :malformed}

  defp size_entries(read, box, count, bits, walk) do
    with {:ok, entries, walk} <- entries(read, box, 12, count, bits, walk),
         do: {:ok, {count, {bits, entries}}, walk}
  end

  defp entries(read, box, offset, count, bits, walk) do
    with {:ok, walk} <- Walk.step(walk, count),
         {:ok, bytes} <- Box.contents(read, box, offset, div(count * bits + 7, 8)) do
      {:ok, bytes, walk}
    end
  end

  @doc """
  Calls `fun` with each chunk that holds any bytes and the accumulator, in the
  order the table lists them, until it returns an error.
  """
  @spec reduce_chunks(t(), acc, (chunk(), acc -> {:ok, acc} | {:error, reason})) ::
          {:ok, acc} | {:error, :malformed | reason}
        when acc: term(), reason: term()
  def reduce_chunks(%__MODULE__{} = table, acc, fun), do: next_chunk(table, 1, nil, acc, fun)

  # Every chunk has been read: a run or a sample left over belongs to none.
  defp next_chunk(%{offsets: "", runs: "", sizes: {0, _size}}, _number, _per_chunk, acc, _fun),
    do: {:ok, acc}

  defp next_chunk(%{offsets: ""}, _number, _per_chunk, _acc, _fun), do: {:error, :malformed}

  defp next_chunk(table, number, per_chunk, acc, fun) do
    {per_chunk, runs} = samples_per_chunk(table.runs, number, per_chunk)
    offset_bits = table.offset_bits
    <<offset::size(^offset_bits), offsets::binary>> = table.offsets

    with {:ok, length, sizes} <- take_samples(table.sizes, per_chunk),
         {:ok, acc} <- visit(offset, length, acc, fun) do
      next_chunk(
        %{table | offsets: offsets, runs: runs, sizes: sizes},
        number + 1,
        per_chunk,
        acc,
        fun
      )
    end
  end

  defp samples_per_chunk(
         <<number::32, per_chunk::32, _description::32, runs::binary>>,
         number,
         _previous
       ),
       do: {per_chunk, runs}

  defp samples_per_chunk(runs, _number, per_chunk), do: {per_chunk, runs}

  # `nil` samples: the first run does not start at the first chunk.
  defp take_samples(_sizes, nil), do: {:error, :malformed}
  defp take_samples({left, _size}, count) when count > left, do: {:error, :malformed}

  defp take_samples({left, {bits, entries}}, count) do
    {length, entries} = sum(entries, bits, count, 0)
    {:ok, length, {left - count, {bits, entries}}}
  end

  defp take_samples({left, size}, count), do: {:ok, count * size, {left - count, size}}

  defp sum(entries, _bits, 0, total), do: {total, entries}

  defp sum(entries, bits, count, total) do
    <<size::size(^bits), entries::bitstring>> = entries
    sum(entries, bits, count - 1, total + size)
  end

  defp visit(_offset, 0, acc, _fun), do: {:ok, acc}
  defp visit(offset, length, acc, fun), do: fun.({offset, offset + length}, acc)
end
