defmodule Tymeslot.Test.VideoBuilder do
  @moduledoc """
  Builds MP4 and WebM files box by box, for tests of the code that walks their
  structure. They hold the structure a video has and no decodable picture; a
  real one is in `Tymeslot.Test.MediaFixtures`.
  """

  @type box :: binary()

  @typedoc """
  A track for `mp4_with_tracks/2`. `chunks` lists the samples of each chunk.
  Optional: `sizes`, how the sample sizes are stored (`:table`, the default,
  `:fixed`, or 4, 8 or 16 for the compact table with entries of that many
  bits); `references`, a list of `{type, track_ids}`; and `offsets`, a
  function that is given the chunks' offsets and returns the ones to write.
  """
  @type track :: %{
          required(:id) => pos_integer(),
          required(:handler) => String.t(),
          required(:chunks) => [[binary()]],
          optional(:sizes) => :table | :fixed | 4 | 8 | 16,
          optional(:references) => [{String.t(), [pos_integer()]}],
          optional(:offsets) => ([non_neg_integer()] -> [non_neg_integer()])
        }

  @doc "An MP4 of the given boxes, after its `ftyp`."
  @spec mp4([box()]) :: binary()
  def mp4(boxes), do: IO.iodata_to_binary([mp4_box("ftyp", "isom") | boxes])

  @doc "One MP4 box."
  @spec mp4_box(String.t(), binary()) :: box()
  def mp4_box(type, payload), do: <<8 + byte_size(payload)::32, type::binary, payload::binary>>

  @doc """
  An MP4 whose tracks' chunks are interleaved in one `mdat`, the first chunk
  of each track first. Options: `moov: :first` puts the movie box ahead of the
  media data (by default it follows); `offset_bits: 64` writes `co64` tables;
  `mdat_size_bits: 64` gives the `mdat` a 64-bit size; `in_moov` is boxes to
  add to the movie box; `after` is boxes to end the file with.
  """
  @spec mp4_with_tracks([track()], keyword()) :: binary()
  def mp4_with_tracks(tracks, opts \\ []) do
    ftyp = mp4_box("ftyp", "isom")
    {media, offsets} = interleave(tracks)

    mdat_header =
      case Keyword.get(opts, :mdat_size_bits, 32) do
        32 -> <<8 + byte_size(media)::32, "mdat">>
        64 -> <<1::32, "mdat", 16 + byte_size(media)::64>>
      end

    mdat = mdat_header <> media
    moov = fn base -> moov(tracks, offsets, base + byte_size(mdat_header), opts) end
    trailer = Keyword.get(opts, :after, "")

    case Keyword.get(opts, :moov, :last) do
      :last ->
        ftyp <> mdat <> moov.(byte_size(ftyp)) <> trailer

      :first ->
        # The movie box is the same size whatever the offsets in it.
        moov_size = byte_size(moov.(0))
        ftyp <> moov.(byte_size(ftyp) + moov_size) <> mdat <> trailer
    end
  end

  # The media data, and the offset into it of each track's chunks, by track ID.
  defp interleave(tracks) do
    rounds = tracks |> Enum.map(&length(&1.chunks)) |> Enum.max()

    chunks =
      for round <- 0..(rounds - 1)//1, track <- tracks, chunk = Enum.at(track.chunks, round) do
        {track.id, IO.iodata_to_binary(chunk)}
      end

    {media, offsets} =
      Enum.reduce(chunks, {"", %{}}, fn {id, bytes}, {media, offsets} ->
        {media <> bytes, Map.update(offsets, id, [byte_size(media)], &[byte_size(media) | &1])}
      end)

    {media, Map.new(offsets, fn {id, reversed} -> {id, Enum.reverse(reversed)} end)}
  end

  defp moov(tracks, offsets, base, opts) do
    traks =
      for track <- tracks do
        adjust = Map.get(track, :offsets, & &1)
        chunk_offsets = offsets |> Map.get(track.id, []) |> Enum.map(&(&1 + base)) |> adjust.()
        trak(track, chunk_offsets, Keyword.get(opts, :offset_bits, 32))
      end

    mp4_box("moov", IO.iodata_to_binary([traks, Keyword.get(opts, :in_moov, "")]))
  end

  defp trak(track, chunk_offsets, offset_bits) do
    stbl =
      mp4_box("stbl", stsc(track.chunks) <> sizes(track) <> offsets(chunk_offsets, offset_bits))

    mdia =
      mp4_box("hdlr", <<0::64, track.handler::binary, 0::96, 0>>) <> mp4_box("minf", stbl)

    mp4_box("trak", tkhd(track.id) <> references(track) <> mp4_box("mdia", mdia))
  end

  defp tkhd(id), do: mp4_box("tkhd", <<0::32, 0::64, id::32, 0::512>>)

  defp references(%{references: references}) do
    mp4_box(
      "tref",
      for(
        {type, ids} <- references,
        into: "",
        do: mp4_box(type, for(id <- ids, into: "", do: <<id::32>>))
      )
    )
  end

  defp references(_track), do: ""

  defp stsc(chunks) do
    runs =
      chunks
      |> Enum.with_index(1)
      |> Enum.chunk_by(fn {samples, _number} -> length(samples) end)
      |> Enum.map(fn [{samples, first} | _rest] -> <<first::32, length(samples)::32, 1::32>> end)

    mp4_box("stsc", IO.iodata_to_binary([<<0::32, length(runs)::32>> | runs]))
  end

  defp sizes(track) do
    sizes = track.chunks |> List.flatten() |> Enum.map(&byte_size/1)

    case Map.get(track, :sizes, :table) do
      :table ->
        mp4_box("stsz", <<0::32, 0::32, length(sizes)::32, table(sizes, 32)::binary>>)

      :fixed ->
        [size] = Enum.uniq(sizes)
        mp4_box("stsz", <<0::32, size::32, length(sizes)::32>>)

      bits ->
        mp4_box("stz2", <<0::32, 0::24, bits, length(sizes)::32, table(sizes, bits)::binary>>)
    end
  end

  defp offsets(offsets, 32),
    do: mp4_box("stco", <<0::32, length(offsets)::32, table(offsets, 32)::binary>>)

  defp offsets(offsets, 64),
    do: mp4_box("co64", <<0::32, length(offsets)::32, table(offsets, 64)::binary>>)

  # Entries of `bits` each, padded to a whole byte.
  defp table(values, bits) do
    entries = for value <- values, into: <<>>, do: <<value::size(bits)>>
    padding = rem(8 - rem(bit_size(entries), 8), 8)
    <<entries::bitstring, 0::size(padding)>>
  end

  @doc "The boxes a run of MP4 boxes with 32-bit sizes consists of, as `{type, payload}`."
  @spec mp4_children(binary()) :: [{String.t(), binary()}]
  def mp4_children(<<>>), do: []

  def mp4_children(<<size::32, type::binary-size(4), rest::binary>>) do
    <<payload::binary-size(^size - 8), rest::binary>> = rest
    [{type, payload} | mp4_children(rest)]
  end

  @doc "A WebM: the EBML header, then a segment of known size holding `elements`."
  @spec webm(binary()) :: binary()
  def webm(elements), do: ebml(0x1A45DFA3, ebml(0x4282, "webm")) <> ebml(0x18538067, elements)

  @doc "An element with its size in the fewest bytes, as most muxers write it."
  @spec ebml(pos_integer(), binary()) :: binary()
  def ebml(id, payload) do
    <<:binary.encode_unsigned(id)::binary, ebml_size(byte_size(payload))::binary,
      payload::binary>>
  end

  defp ebml_size(size) when size < 0x7F, do: <<1::1, size::7>>
  defp ebml_size(size) when size < 0x3FFF, do: <<1::2, size::14>>
  defp ebml_size(size), do: <<0x01, size::56>>

  @doc "An element of unknown size, which runs to wherever `payload` does."
  @spec ebml_unknown(pos_integer(), binary()) :: binary()
  def ebml_unknown(id, payload),
    do: <<:binary.encode_unsigned(id)::binary, 0x01FFFFFFFFFFFFFF::64, payload::binary>>

  @doc "Reads `contents` as `Tymeslot.Media.VideoMetadata` reads a file."
  @spec reader(binary()) :: Tymeslot.Media.VideoMetadata.reader()
  def reader(contents) do
    fn position, length ->
      case binary_part(contents, position, min(length, byte_size(contents) - position)) do
        "" -> :eof
        bytes -> {:ok, bytes}
      end
    end
  end
end
