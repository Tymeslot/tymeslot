defmodule Tymeslot.Media.VideoMetadata.Webm.Track do
  @moduledoc """
  Removes the tracks of a WebM that are neither picture nor sound.

  A subtitle or metadata track can carry a camera's position, second by
  second, as in an MP4 (`Tymeslot.Media.VideoMetadata.Mp4.Track`). A
  `TrackEntry` says what a track is and gives its number; the track's data is in
  the clusters, in blocks that each open with that number. The entry and every
  one of the blocks are replaced by `Void` elements, and so is what the seek
  index (`Cues`) holds on the track, so nothing names a track that is not there.
  """

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Walk
  alias Tymeslot.Media.VideoMetadata.Webm.Element

  @segment 0x18538067
  @cluster 0x1F43B675
  @simple_block 0xA3
  @block_group 0xA0
  @block 0xA1
  @crc32 0xBF

  # The seek index: a `Cues` holds a `CuePoint` for each time in it, holding a
  # `CueTrackPositions` for each track.
  @cues 0x1C53BB6B
  @cue_point 0xBB
  @cue_track_positions 0xB7
  @cue_track 0xF7

  # In a TrackEntry.
  @track_number 0xD7
  @track_type 0x83

  @video 1
  @audio 2

  @enforce_keys [:number, :kept?]
  defstruct [:number, :kept?]

  @typedoc "A track's number, nil when it states none, and whether it is picture or sound."
  @type t :: %__MODULE__{number: non_neg_integer() | nil, kept?: boolean()}

  @type error :: {:error, :malformed | :too_many_elements | term()}

  @doc "Reads the track described by the `TrackEntry` whose contents are `payload..entry_end`."
  @spec read(VideoMetadata.reader(), non_neg_integer(), non_neg_integer(), Walk.t()) ::
          {:ok, t(), Walk.t()} | error()
  def read(read, payload, entry_end, walk) do
    with {:ok, walk} <- Walk.track(walk),
         {:ok, fields, walk} <-
           fields(read, payload, entry_end, [@track_number, @track_type], walk),
         {:ok, number} <- unsigned(read, fields[@track_number]),
         {:ok, type} <- unsigned(read, fields[@track_type]) do
      {:ok, %__MODULE__{number: number, kept?: type in [@video, @audio]}, walk}
    end
  end

  defp unsigned(_read, nil), do: {:ok, nil}
  defp unsigned(read, {payload, data_size}), do: Element.unsigned(read, payload, data_size)

  # The contents of the wanted elements directly inside another, by ID.
  defp fields(read, position, limit, wanted, walk) do
    reduce_children(read, position, limit, %{}, walk, fn id, _start, contents, found, walk ->
      {:ok, if(id in wanted, do: Map.put(found, id, contents), else: found), walk}
    end)
  end

  # Calls `fun` with the ID, the start and the contents (where they are, and
  # their size) of each element directly inside another.
  defp reduce_children(_read, limit, limit, acc, walk, _fun), do: {:ok, acc, walk}

  defp reduce_children(read, position, limit, acc, walk, fun) do
    with {:ok, walk} <- Walk.step(walk),
         {:ok, id, header_length, data_size} when is_integer(data_size) <-
           Element.header(read, position, limit),
         payload = position + header_length,
         {:ok, acc, walk} <- fun.(id, position, {payload, data_size}, acc, walk) do
      reduce_children(read, payload + data_size, limit, acc, walk, fun)
    else
      {:ok, _id, _header_length, :unknown} -> {:error, :malformed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Records the removal of every block of the `removed` tracks, and of their
  places in the seek index, from a file of `size` bytes. Refuses a file in
  which a `kept` track shares a number with one of them.
  """
  @spec remove_blocks(VideoMetadata.reader(), non_neg_integer(), [t()], [t()], Walk.t()) ::
          {:ok, Walk.t()} | error()
  def remove_blocks(read, size, removed, kept, walk) do
    numbers = numbers(removed)

    if MapSet.disjoint?(numbers, numbers(kept)),
      do: scan(read, 0, size, numbers, false, walk),
      else: {:error, :malformed}
  end

  defp numbers(tracks),
    do: for(%{number: number} when number != nil <- tracks, into: MapSet.new(), do: number)

  defp scan(_read, limit, limit, _numbers, _in_cluster?, walk), do: {:ok, walk}

  defp scan(read, position, limit, numbers, in_cluster?, walk) do
    with {:ok, walk} <- Walk.step(walk),
         {:ok, id, header_length, data_size} <- Element.header(read, position, limit),
         payload = position + header_length,
         {:ok, next, walk} <-
           walk_element(id, data_size, position, payload, {read, numbers, in_cluster?}, walk) do
      scan(read, next, limit, numbers, in_cluster?, walk)
    end
  end

  # Clusters do not nest, and each one of known size is held until the walk is
  # back out of it.
  defp walk_element(@cluster, _data_size, _start, _payload, {_read, _numbers, true}, _walk),
    do: {:error, :malformed}

  defp walk_element(@cluster, data_size, _start, payload, {read, numbers, false}, walk)
       when is_integer(data_size) do
    cluster_end = payload + data_size

    with {:ok, walk} <- scan(read, payload, cluster_end, numbers, true, walk),
         do: {:ok, cluster_end, walk}
  end

  defp walk_element(id, _data_size, _start, payload, _context, walk)
       when id in [@segment, @cues],
       do: {:ok, payload, walk}

  defp walk_element(id, :unknown, _start, _payload, _context, _walk)
       when id in [@simple_block, @block_group, @block, @cue_point, @crc32],
       do: {:error, :malformed}

  # As in the walk for metadata, an element of unknown size is stepped into.
  defp walk_element(_id, :unknown, _start, payload, _context, walk), do: {:ok, payload, walk}

  # A checksum over its parent, which voiding a block in it falsifies.
  defp walk_element(@crc32, data_size, start, payload, _context, walk),
    do: void(start, payload + data_size, walk)

  defp walk_element(@simple_block, data_size, start, payload, {read, numbers, _in_cluster?}, walk) do
    with {:ok, number} <- Element.leading_vint(read, payload, data_size),
         do: void_if(number in numbers, start, payload + data_size, walk)
  end

  defp walk_element(@block_group, data_size, start, payload, {read, numbers, _in_cluster?}, walk) do
    group_end = payload + data_size

    with {:ok, fields, walk} <- fields(read, payload, group_end, [@block], walk),
         {:ok, number} <- block_number(read, fields[@block]),
         do: void_if(number in numbers, start, group_end, walk)
  end

  # One time in the seek index, with where each track's block for it is. One
  # left with no track is voided whole, as the format requires it to have one.
  defp walk_element(@cue_point, data_size, start, payload, {read, numbers, _in_cluster?}, walk) do
    point_end = payload + data_size

    with {:ok, {removed, kept?}, walk} <- cue_positions(read, payload, point_end, numbers, walk) do
      if removed == [] or kept?,
        do: void_all(removed, point_end, walk),
        else: void(start, point_end, walk)
    end
  end

  defp walk_element(_id, data_size, _start, payload, _context, walk),
    do: {:ok, payload + data_size, walk}

  # Where the positions of removed tracks are, and whether there is another.
  defp cue_positions(read, payload, point_end, numbers, walk) do
    reduce_children(read, payload, point_end, {[], false}, walk, fn
      @cue_track_positions, start, {payload, data_size}, {removed, kept?}, walk ->
        positions_end = payload + data_size

        with {:ok, fields, walk} <- fields(read, payload, positions_end, [@cue_track], walk),
             {:ok, number} <- unsigned(read, fields[@cue_track]) do
          if number in numbers,
            do: {:ok, {[{start, positions_end} | removed], kept?}, walk},
            else: {:ok, {removed, true}, walk}
        end

      _id, _start, _contents, acc, walk ->
        {:ok, acc, walk}
    end)
  end

  defp void_all([], next, walk), do: {:ok, next, walk}

  defp void_all([{start, element_end} | elements], next, walk) do
    with {:ok, _element_end, walk} <- void(start, element_end, walk),
         do: void_all(elements, next, walk)
  end

  defp block_number(_read, nil), do: {:ok, nil}
  defp block_number(read, {payload, size}), do: Element.leading_vint(read, payload, size)

  defp void_if(true, start, element_end, walk), do: void(start, element_end, walk)
  defp void_if(false, _start, element_end, walk), do: {:ok, element_end, walk}

  defp void(start, element_end, walk) do
    with {:ok, walk} <- Walk.remove_piece(walk, Element.void(start, element_end)),
         do: {:ok, element_end, walk}
  end
end
