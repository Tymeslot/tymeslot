defmodule Tymeslot.Media.VideoMetadata.Webm do
  @moduledoc """
  Finds the metadata in a WebM (Matroska) file, for
  `Tymeslot.Media.VideoMetadata` to overwrite.

  Each of these elements is replaced by a `Void` element of the same length
  with its contents zeroed:

    * `Tags`: free-form metadata, where location, device and capture details
      are written;
    * `Attachments`: embedded files, such as cover art;
    * `Title` and `DateUTC` in the segment `Info`: the recording's name and
      the time it was made;
    * every track that is neither picture nor sound, and its data
      (`Tymeslot.Media.VideoMetadata.Webm.Track`);
    * `CRC-32`: a checksum over its parent, which voiding a sibling would
      falsify. An element without one is valid.

  The walk is flat: it steps into the `Segment`, its `Info` and its `Tracks`,
  and into any element of unknown size, and over everything else. Browsers
  recording with `MediaRecorder` write the segment and every cluster with an
  unknown size, which ends wherever the next element that cannot be its child
  begins, so stepping into a cluster and carrying on at the same level reads it
  correctly. Matroska element IDs are unique across levels, so an ID matched
  this way can only be the element it names. Only a file with a track to remove
  is walked a second time, through every cluster.
  """

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Walk
  alias Tymeslot.Media.VideoMetadata.Webm.Element
  alias Tymeslot.Media.VideoMetadata.Webm.Track

  @segment 0x18538067
  @info 0x1549A966
  @tracks 0x1654AE6B
  @track_entry 0xAE

  @descend [@segment, @info, @tracks]
  @neutralise [
    # Tags
    0x1254C367,
    # Attachments
    0x1941A469,
    # Info > Title
    0x7BA9,
    # Info > DateUTC
    0x4461,
    # CRC-32
    0xBF
  ]

  @doc """
  Returns the patches that remove the metadata from a file of `size` bytes, in
  the order to apply them, `{:error, :malformed}` when its elements do not
  exactly fill it, or `{:error, :too_many_elements}` when it is over the bounds
  of `Tymeslot.Media.VideoMetadata.Walk`.
  """
  @spec patches(VideoMetadata.reader(), non_neg_integer()) ::
          {:ok, [VideoMetadata.patch()]} | {:error, :malformed | :too_many_elements | term()}
  def patches(read, size) do
    with {:ok, tracks, walk} <- scan(read, 0, size, [], Walk.new()),
         {:ok, walk} <- remove_blocks(read, size, tracks, walk),
         do: {:ok, walk.patches}
  end

  # The blocks are recorded last, so voided first: the track entry is the only
  # record of which blocks to remove, and a strip cut short before it is voided
  # can be run again.
  defp remove_blocks(read, size, tracks, walk) do
    case Enum.split_with(tracks, & &1.kept?) do
      {_kept, []} -> {:ok, walk}
      {kept, removed} -> Track.remove_blocks(read, size, removed, kept, walk)
    end
  end

  defp scan(_read, position, size, tracks, walk) when position == size, do: {:ok, tracks, walk}

  defp scan(read, position, size, tracks, walk) do
    with {:ok, walk} <- Walk.step(walk),
         {:ok, id, header_length, data_size} <- Element.header(read, position, size) do
      payload = position + header_length

      case element_action(id, data_size) do
        :descend ->
          scan(read, payload, size, tracks, walk)

        :track ->
          entry_end = payload + data_size

          with {:ok, track, walk} <- Track.read(read, payload, entry_end, walk),
               {:ok, walk} <- void_unless(track.kept?, position, entry_end, walk) do
            scan(read, entry_end, size, [track | tracks], walk)
          end

        :neutralise ->
          element_end = payload + data_size

          with {:ok, walk} <- Walk.remove(walk, Element.void(position, element_end)) do
            scan(read, element_end, size, tracks, walk)
          end

        :skip ->
          scan(read, payload + data_size, size, tracks, walk)

        :malformed ->
          {:error, :malformed}
      end
    end
  end

  defp element_action(id, _data_size) when id in @descend, do: :descend

  defp element_action(id, :unknown) when id in [@track_entry | @neutralise], do: :malformed
  defp element_action(@track_entry, _data_size), do: :track
  defp element_action(id, _data_size) when id in @neutralise, do: :neutralise
  defp element_action(_id, :unknown), do: :descend
  defp element_action(_id, _data_size), do: :skip

  defp void_unless(true, _start, _element_end, walk), do: {:ok, walk}

  defp void_unless(false, start, element_end, walk),
    do: Walk.remove(walk, Element.void(start, element_end))
end
