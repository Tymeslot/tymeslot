defmodule Tymeslot.Media.VideoMetadata.Mp4.Track do
  @moduledoc """
  Removes the tracks of an MP4 that are neither picture nor sound.

  Cameras and drones record their position as a track of its own, beside the
  video: GoPro and DJI as timed data, DJI also as subtitles. A background video
  plays none of these, and nothing says which of them hold a position, so every
  track whose handler is not `vide` or `soun` goes, timecodes and chapter
  titles included.

  A track is a `trak` box describing samples that lie elsewhere, in a media
  data (`mdat`) box, among the video's own. Its samples are found through its
  sample table and zeroed, and only then is the `trak` turned into a `free`
  box: the table is the only record of where the samples are, so a strip cut
  short in between can be run again and still find them. References to the track
  from the ones kept (`tref`, to a timecode or chapter track) are erased, so
  none names a track that is not there.

  The sample table is not trusted. The file is refused as `:malformed` if the
  samples to be zeroed are not wholly inside media data, or share any byte with
  a track that is kept.
  """

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Mp4.Box
  alias Tymeslot.Media.VideoMetadata.Mp4.SampleTable
  alias Tymeslot.Media.VideoMetadata.Walk

  @kept_handlers ~w(vide soun)

  # A track refers to a handful of others at most.
  @max_reference_bytes 4_096

  @enforce_keys [:box, :boxes, :kept?]
  defstruct [:box, :boxes, :kept?]

  @typedoc """
  A track's own box, the boxes found in it that say what it is and where its
  samples are (`hdlr`, `minf`, `tkhd`, `tref`), and whether it is picture or
  sound.
  """
  @type t :: %__MODULE__{box: Box.t(), boxes: %{binary() => Box.t()}, kept?: boolean()}

  @type error :: {:error, :malformed | :too_many_elements | term()}

  @doc "The track described by `box`, given the `boxes` found in it."
  @spec new(VideoMetadata.reader(), Box.t(), %{binary() => Box.t()}) :: {:ok, t()} | error()
  def new(read, box, boxes) do
    with {:ok, handler} <- handler(read, boxes),
         do: {:ok, %__MODULE__{box: box, boxes: boxes, kept?: handler in @kept_handlers}}
  end

  defp handler(read, %{"hdlr" => hdlr}), do: Box.contents(read, hdlr, 8, 4)
  defp handler(_read, _boxes), do: {:ok, nil}

  @doc """
  Returns every patch for the file: those already recorded in `walk`, and
  those that remove the `removed` tracks from beside the `kept` ones.
  """
  @spec remove(VideoMetadata.reader(), non_neg_integer(), [t()], [t()], Walk.t()) ::
          {:ok, [VideoMetadata.patch()]} | error()
  def remove(read, size, removed, kept, walk) do
    with {:ok, chunks, walk} <- chunks(read, removed, walk),
         chunks = merge(chunks),
         :ok <- check_media_data(read, 0, size, chunks),
         {:ok, walk} <- check_unshared(read, kept, chunks, walk),
         {:ok, walk} <- erase_references(read, removed, kept, walk) do
      zeros = Enum.map(chunks, fn {start, chunk_end} -> {start, {:zeros, chunk_end - start}} end)

      {:ok, zeros ++ walk.patches ++ Enum.flat_map(removed, &Box.erase(&1.box))}
    end
  end

  defp chunks(read, tracks, walk) do
    collect = fn chunk, {chunks, walk} ->
      with {:ok, walk} <- Walk.remove_piece(walk, []), do: {:ok, {[chunk | chunks], walk}}
    end

    reduced =
      reduce(tracks, {[], walk}, fn track, {chunks, walk} ->
        with {:ok, table, walk} <- SampleTable.load(read, track.boxes["minf"], walk),
             do: SampleTable.reduce_chunks(table, {chunks, walk}, collect)
      end)

    with {:ok, {chunks, walk}} <- reduced, do: {:ok, chunks, walk}
  end

  # In file order, with chunks that touch or overlap joined into one.
  defp merge(chunks) do
    chunks
    |> Enum.sort()
    |> Enum.reduce([], fn
      {start, chunk_end}, [{merged_start, merged_end} | merged] when start <= merged_end ->
        [{merged_start, max(merged_end, chunk_end)} | merged]

      chunk, merged ->
        [chunk | merged]
    end)
    |> Enum.reverse()
  end

  # Walks the top level of the file alongside the chunks. The main walk has
  # already counted these boxes.
  defp check_media_data(_read, _position, _size, []), do: :ok
  defp check_media_data(_read, size, size, _chunks), do: {:error, :malformed}

  defp check_media_data(read, position, size, chunks) do
    with {:ok, type, box} <- Box.header(read, position, size) do
      {before_end, later} = Enum.split_while(chunks, fn {start, _end} -> start < box.end end)

      if before_end == [] or (type == "mdat" and Enum.all?(before_end, &inside?(&1, box))),
        do: check_media_data(read, box.end, size, later),
        else: {:error, :malformed}
    end
  end

  defp inside?({start, chunk_end}, box), do: start >= box.payload and chunk_end <= box.end

  defp check_unshared(_read, _kept, [], walk), do: {:ok, walk}

  defp check_unshared(read, kept, chunks, walk) do
    removed = List.to_tuple(chunks)

    reduce(kept, walk, fn track, walk ->
      with {:ok, table, walk} <- SampleTable.load(read, track.boxes["minf"], walk) do
        SampleTable.reduce_chunks(table, walk, fn chunk, walk ->
          if shared?(chunk, removed, 0, tuple_size(removed)),
            do: {:error, :malformed},
            else: {:ok, walk}
        end)
      end
    end)
  end

  # A binary search. The removed chunks are in order and apart from each other,
  # so one that ends before `start` rules out all below it, and one that starts
  # after `chunk_end` all above.
  defp shared?(_chunk, _removed, low, high) when low >= high, do: false

  defp shared?({start, chunk_end} = chunk, removed, low, high) do
    middle = div(low + high, 2)

    case elem(removed, middle) do
      {_start, removed_end} when removed_end <= start ->
        shared?(chunk, removed, middle + 1, high)

      {removed_start, _end} when removed_start >= chunk_end ->
        shared?(chunk, removed, low, middle)

      _overlapping ->
        true
    end
  end

  defp erase_references(read, removed, kept, walk) do
    with {:ok, ids} <- reduce(removed, MapSet.new(), &add_id(read, &1, &2)) do
      reduce(kept, walk, fn
        %{boxes: %{"tref" => tref}}, walk ->
          erase_references_in(read, tref.payload, tref.end, ids, walk)

        _track, walk ->
          {:ok, walk}
      end)
    end
  end

  # The ID follows the creation and modification times, 32-bit each in version
  # 0 of the header and 64-bit in version 1.
  defp add_id(read, %{boxes: %{"tkhd" => tkhd}}, ids) do
    with {:ok, <<version, _flags::24>>} <- Box.contents(read, tkhd, 0, 4),
         {:ok, <<id::32>>} <- Box.contents(read, tkhd, if(version == 1, do: 20, else: 12), 4),
         do: {:ok, MapSet.put(ids, id)}
  end

  defp add_id(_read, _track, ids), do: {:ok, ids}

  defp erase_references_in(_read, limit, limit, _ids, walk), do: {:ok, walk}

  # Each box in a `tref` is one kind of reference, holding the IDs of the
  # tracks it is to.
  defp erase_references_in(read, position, limit, ids, walk) do
    with {:ok, walk} <- Walk.step(walk),
         {:ok, _type, box} <- Box.header(read, position, limit),
         {:ok, referenced} <- referenced_ids(read, box),
         {:ok, walk} <- erase_if(Enum.any?(referenced, &(&1 in ids)), box, walk) do
      erase_references_in(read, box.end, limit, ids, walk)
    end
  end

  defp referenced_ids(_read, box) when box.end - box.payload > @max_reference_bytes,
    do: {:error, :malformed}

  defp referenced_ids(read, box) do
    with {:ok, bytes} <- Box.contents(read, box, 0, box.end - box.payload),
         do: {:ok, for(<<id::32 <- bytes>>, do: id)}
  end

  defp erase_if(false, _box, walk), do: {:ok, walk}
  defp erase_if(true, box, walk), do: Walk.remove(walk, Box.erase(box))

  # `Enum.reduce/3` over steps that may fail, stopping at the first that does.
  defp reduce(items, acc, fun) do
    Enum.reduce_while(items, {:ok, acc}, fn item, {:ok, acc} ->
      case fun.(item, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
