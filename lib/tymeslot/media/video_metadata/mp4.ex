defmodule Tymeslot.Media.VideoMetadata.Mp4 do
  @moduledoc """
  Finds the metadata in an MP4 (ISO base media) file, for
  `Tymeslot.Media.VideoMetadata` to overwrite.

  Metadata lives in boxes the player never needs to decode the video:

    * `udta`, user data: Android's `©xyz` location, 3GPP `loci`, device and
      software names;
    * `meta`: Apple's keyed metadata, including
      `com.apple.quicktime.location.ISO6709`, and iTunes-style tags;
    * `uuid`: vendor extensions, XMP among them.

  Each is renamed `free` with its contents zeroed, at the top level, in the
  movie (`moov`) and in each track (`trak`). The creation and modification
  times in the movie, track and media headers (`mvhd`, `tkhd`, `mdhd`) record
  when the video was shot, and are zeroed, which the format defines as
  unknown.

  A track that is neither picture nor sound is removed whole, its samples
  included, by `Tymeslot.Media.VideoMetadata.Mp4.Track`: action cameras and
  drones write their position into one, second by second. In a fragmented file
  the samples are described fragment by fragment instead of in the track, so
  one that carries such a track is refused.
  """

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Mp4.Box
  alias Tymeslot.Media.VideoMetadata.Mp4.Track
  alias Tymeslot.Media.VideoMetadata.Walk

  @descend ~w(moov mdia)
  @neutralise ~w(udta meta uuid)
  @timestamped ~w(mvhd tkhd mdhd)

  # What `Track` needs to know of a track.
  @track_boxes ~w(hdlr minf tkhd tref)

  # `mvex` announces fragments, and `moof` opens each one.
  @fragment_boxes ~w(mvex moof)

  # The boxes walked into nest three deep, `moov` > `trak` > `mdia`. Every
  # level is held until the walk is back out of it, so a file nesting them
  # further is refused.
  @max_depth 3

  @doc """
  Returns the patches that remove the metadata from a file of `size` bytes, in
  the order to apply them. Refuses with `{:error, :malformed}` when its boxes
  do not exactly fill it, or its sample tables do not add up;
  `{:error, :fragmented_data_track}` when it is fragmented and carries a track
  that is neither picture nor sound; and `{:error, :too_many_elements}` when it
  is over the bounds of `Tymeslot.Media.VideoMetadata.Walk`.
  """
  @spec patches(VideoMetadata.reader(), non_neg_integer()) ::
          {:ok, [VideoMetadata.patch()]}
          | {:error, :malformed | :fragmented_data_track | :too_many_elements | term()}
  def patches(read, size) do
    # `track_boxes` is nil outside a track, and inside one the boxes found.
    state = %{walk: Walk.new(), tracks: [], track_boxes: nil, fragmented?: false}

    with {:ok, state} <- scan(read, 0, size, 0, state) do
      case Enum.split_with(state.tracks, & &1.kept?) do
        {_kept, []} -> {:ok, state.walk.patches}
        {_kept, _removed} when state.fragmented? -> {:error, :fragmented_data_track}
        {kept, removed} -> Track.remove(read, size, removed, kept, state.walk)
      end
    end
  end

  defp scan(_read, position, limit, _depth, state) when position == limit, do: {:ok, state}

  defp scan(read, position, limit, depth, state) do
    with {:ok, walk} <- Walk.step(state.walk),
         {:ok, type, box} <- Box.header(read, position, limit),
         {:ok, state} <- note(type, box, %{state | walk: walk}),
         {:ok, state} <- walk_box(type, read, box, depth, state) do
      scan(read, box.end, limit, depth, state)
    end
  end

  defp note(type, _box, state) when type in @fragment_boxes,
    do: {:ok, %{state | fragmented?: true}}

  # A track holds one of each. With a second there is no telling which of them
  # a player goes by.
  defp note(type, _box, %{track_boxes: boxes}) when is_map_key(boxes, type),
    do: {:error, :malformed}

  defp note(type, box, %{track_boxes: %{} = boxes} = state) when type in @track_boxes,
    do: {:ok, %{state | track_boxes: Map.put(boxes, type, box)}}

  defp note(_type, _box, state), do: {:ok, state}

  defp walk_box(type, _read, _box, @max_depth, _state) when type in ["trak" | @descend],
    do: {:error, :malformed}

  defp walk_box("trak", read, box, depth, %{track_boxes: nil} = state) do
    with {:ok, walk} <- Walk.track(state.walk),
         {:ok, state} <-
           scan(read, box.payload, box.end, depth + 1, %{state | walk: walk, track_boxes: %{}}),
         {:ok, track} <- Track.new(read, box, state.track_boxes) do
      {:ok, %{state | tracks: [track | state.tracks], track_boxes: nil}}
    end
  end

  defp walk_box("trak", _read, _box, _depth, _state), do: {:error, :malformed}

  defp walk_box(type, read, box, depth, state) when type in @descend,
    do: scan(read, box.payload, box.end, depth + 1, state)

  defp walk_box(type, _read, box, _depth, state) when type in @neutralise,
    do: remove(state, Box.erase(box))

  defp walk_box(type, read, box, _depth, state) when type in @timestamped do
    with {:ok, timestamps} <- timestamp_patches(read, box), do: remove(state, timestamps)
  end

  defp walk_box(_type, _read, _box, _depth, state), do: {:ok, state}

  defp remove(state, patches) do
    with {:ok, walk} <- Walk.remove(state.walk, patches), do: {:ok, %{state | walk: walk}}
  end

  # A full box: version and flags, then the two times, 32-bit in version 0
  # and 64-bit in version 1. Already-zero times are left alone, so a second
  # pass over a stripped file changes nothing.
  defp timestamp_patches(read, box) do
    case Box.contents(read, box, 0, min(20, box.end - box.payload)) do
      {:ok, <<0, _flags::24, times::binary-size(8), _rest::binary>>} ->
        {:ok, zero_unless_zero(box.payload + 4, times)}

      {:ok, <<1, _flags::24, times::binary-size(16), _rest::binary>>} ->
        {:ok, zero_unless_zero(box.payload + 4, times)}

      {:ok, _other} ->
        {:error, :malformed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp zero_unless_zero(position, times) do
    if times == :binary.copy(<<0>>, byte_size(times)),
      do: [],
      else: [{position, {:zeros, byte_size(times)}}]
  end
end
