defmodule Tymeslot.Media.VideoMetadata.TracksTest do
  @moduledoc """
  Covers the removal of tracks that are neither picture nor sound, which is
  where action cameras and drones write their position.
  """

  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  import Tymeslot.Test.VideoBuilder

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Mp4
  alias Tymeslot.Media.VideoMetadata.Webm
  alias Tymeslot.Test.MediaFixtures

  @video %{id: 1, handler: "vide", chunks: [["VIDEO-1", "VIDEO-02"], ["VIDEO-3"], ["VIDEO-4"]]}
  @audio %{id: 2, handler: "soun", chunks: [["AUDIO-1"], ["AUDIO-2"]]}
  @gps %{id: 3, handler: "meta", chunks: [["GPS-1", "GPS-02"], ["GPS-003"]]}

  # Matroska track types.
  @webm_video 1
  @webm_audio 2
  @webm_subtitle 0x11
  @webm_metadata 0x21

  describe "a real recording with a position in its subtitles" do
    for name <- ["gps_track.mp4", "gps_track.webm"] do
      test "is published without them: #{name}" do
        path = MediaFixtures.temp_copy!(unquote(name))
        original = File.read!(path)
        assert length(:binary.matches(original, "51.5007")) == 4

        assert {:ok, :stripped} = VideoMetadata.strip(path)

        stripped = File.read!(path)
        assert byte_size(stripped) == byte_size(original)
        assert :binary.matches(stripped, "51.5007") == []

        assert {:ok, :unchanged} = VideoMetadata.strip(path)
        assert File.read!(path) == stripped
      end
    end
  end

  describe "MP4" do
    for moov <- [:first, :last], offset_bits <- [32, 64], mdat_size_bits <- [32, 64] do
      test "zeroes a data track's samples and nothing else " <>
             "(moov #{moov}, #{offset_bits}-bit offsets, #{mdat_size_bits}-bit mdat size)" do
        contents =
          mp4_with_tracks([@video, @audio, @gps],
            moov: unquote(moov),
            offset_bits: unquote(offset_bits),
            mdat_size_bits: unquote(mdat_size_bits)
          )

        stripped = strip_mp4!(contents)

        assert stripped == with_track_removed(contents, 3)
        refute stripped =~ "GPS"
      end
    end

    test "finds the samples whichever way their sizes are stored" do
      for {sizes, chunks} <- [
            {:fixed, [["GPS-1", "GPS-2"], ["GPS-3"]]},
            {4, [["GPS-1", "GPS-02"], ["GPS-003"]]},
            {8, [["GPS-1", "GPS-02"], ["GPS-003"]]},
            {16, [["GPS-1", "GPS-02"], ["GPS-003"]]}
          ] do
        contents = mp4_with_tracks([@video, Map.merge(@gps, %{sizes: sizes, chunks: chunks})])

        assert strip_mp4!(contents) == with_track_removed(contents, 2), inspect(sizes)
      end
    end

    test "removes every kind of track but picture and sound" do
      for handler <- ["meta", "text", "sbtl", "subt", "tmcd", "camm", "fdsc", "hint"] do
        contents = mp4_with_tracks([@video, %{@gps | handler: handler}])
        assert strip_mp4!(contents) == with_track_removed(contents, 2), handler
      end

      contents = mp4_with_tracks([@video, @audio])
      assert Mp4.patches(reader(contents), byte_size(contents)) == {:ok, []}
    end

    test "removes a track that has no samples, or no sample table" do
      contents = mp4_with_tracks([@video, %{@gps | chunks: []}])
      assert strip_mp4!(contents) == with_track_removed(contents, 2)

      bare = mp4_box("trak", mp4_box("mdia", mp4_box("hdlr", <<0::64, "meta", 0::96, 0>>)))
      contents = mp4_with_tracks([@video], in_moov: bare)
      assert strip_mp4!(contents) == with_track_removed(contents, 2)
    end

    test "erases the references to a removed track, and keeps the others" do
      video = Map.put(@video, :references, [{"tmcd", [3]}, {"sync", [2]}])
      contents = mp4_with_tracks([video, @audio, %{@gps | handler: "tmcd"}])

      stripped = strip_mp4!(contents)

      assert contents =~ mp4_box("tmcd", <<3::32>>) <> mp4_box("sync", <<2::32>>)
      assert stripped =~ mp4_box("free", <<0::32>>) <> mp4_box("sync", <<2::32>>)
    end

    test "a strip cut short at any point is finished by the next one" do
      contents = mp4_with_tracks([@video, @gps])
      {:ok, patches} = Mp4.patches(reader(contents), byte_size(contents))
      assert length(patches) > 3

      for applied <- 0..(length(patches) - 1) do
        interrupted = apply_patches(contents, Enum.take(patches, applied))
        refute strip_mp4!(interrupted) =~ "GPS", "after #{applied} patches"
      end
    end

    test "refuses a fragmented file with such a track, and accepts one without" do
      for extra <- [[in_moov: mp4_box("mvex", "")], [after: mp4_box("moof", "")]] do
        assert mp4_patches([@video, @gps], extra) == {:error, :fragmented_data_track}
        assert mp4_patches([@video, @audio], extra) == {:ok, []}
      end
    end

    @tag :tmp_dir
    test "refuses samples shared with a kept track, and leaves the file untouched", %{
      tmp_dir: tmp_dir
    } do
      # The last chunk's offset moved back into the video chunk before it.
      gps = Map.put(@gps, :offsets, fn [first, last] -> [first, last - 1] end)
      contents = mp4_with_tracks([@video, gps])
      path = Path.join(tmp_dir, "shared.mp4")
      File.write!(path, contents)

      assert {:error, :malformed} = VideoMetadata.strip(path)
      assert File.read!(path) == contents

      # A chunk that only touches its neighbours shares nothing with them.
      assert {:ok, [_patch | _more]} = mp4_patches([@video, @gps])
    end

    test "refuses samples outside the media data" do
      for offsets <- [
            # In the `ftyp` box.
            fn [_first, last] -> [0, last] end,
            # Starting in the `mdat` header.
            fn [_first, last] -> [16, last] end,
            # Running out of the `mdat` into the `moov`.
            fn [first, last] -> [first, last + 10] end,
            # Past the end of the file.
            fn [first, _last] -> [first, 0xFFFFFFF0] end
          ] do
        assert mp4_patches([Map.put(@gps, :offsets, offsets)]) == {:error, :malformed}
      end
    end

    test "refuses sample tables that do not agree" do
      gps = mp4_with_tracks([@gps])

      for {from, to} <- [
            # More chunks than `stco` has room for.
            {<<"stco", 0::32, 2::32>>, <<"stco", 0::32, 3::32>>},
            # Fewer than `stsc` and `stsz` describe.
            {<<"stco", 0::32, 2::32>>, <<"stco", 0::32, 1::32>>},
            # A run of chunks that does not start at the first.
            {<<1::32, 2::32, 1::32>>, <<2::32, 2::32, 1::32>>},
            # More samples in a chunk than there are.
            {<<1::32, 2::32, 1::32>>, <<1::32, 0xFFFFFFFF::32, 1::32>>},
            # Fewer samples in the chunks than there are.
            {<<1::32, 2::32, 1::32>>, <<1::32, 1::32, 1::32>>},
            # No sample sizes.
            {"stsz", "skip"}
          ] do
        assert length(:binary.matches(gps, from)) == 1
        contents = :binary.replace(gps, from, to)

        assert Mp4.patches(reader(contents), byte_size(contents)) == {:error, :malformed},
               inspect(to)
      end
    end

    test "refuses a track with two of a box that says what it is" do
      hdlr = fn handler -> mp4_box("hdlr", <<0::64, handler::binary, 0::96, 0>>) end
      mdia = mp4_box("mdia", hdlr.("vide") <> hdlr.("meta"))
      contents = mp4([mp4_box("moov", mp4_box("trak", mdia))])

      assert Mp4.patches(reader(contents), byte_size(contents)) == {:error, :malformed}
    end

    test "bounds the tracks, the chunks and the table entries of a crafted file" do
      trak = mp4_box("trak", "")
      at_bound = mp4([mp4_box("moov", String.duplicate(trak, 1_000))])
      assert {:ok, [_patch | _more]} = Mp4.patches(reader(at_bound), byte_size(at_bound))

      over = mp4([mp4_box("moov", String.duplicate(trak, 1_001))])
      assert Mp4.patches(reader(over), byte_size(over)) == {:error, :too_many_elements}

      # Every chunk is the same byte, so the file itself stays small.
      assert {:ok, [_patch | _more]} = one_byte_chunks(250_000)
      assert one_byte_chunks(250_001) == {:error, :too_many_elements}

      # The count alone is over the bound, before the table is looked at.
      contents =
        :binary.replace(
          mp4_with_tracks([@gps]),
          <<"stco", 0::32, 2::32>>,
          <<"stco", 0::32, 0xFFFFFFFF::32>>
        )

      assert Mp4.patches(reader(contents), byte_size(contents)) == {:error, :too_many_elements}
    end
  end

  describe "WebM" do
    test "voids a subtitle or metadata track and its blocks, and nothing else" do
      for type <- [@webm_subtitle, @webm_metadata], cluster <- [&ebml/2, &ebml_unknown/2] do
        kept = [track_entry(1, @webm_video), track_entry(2, @webm_audio)]
        entry = track_entry(3, type)
        gps_block = ebml(0xA3, block(3, "GPS-1"))

        # A block with a duration, as a subtitle has, is in a group.
        gps_group = ebml(0xA0, ebml(0xA1, block(3, "GPS-2")) <> ebml(0x9B, <<5>>))
        video_group = ebml(0xA0, ebml(0xA1, block(1, "VIDEO-2")) <> ebml(0x9B, <<5>>))

        build = fn entry, gps_block, gps_group ->
          first = [ebml(0xE7, <<0>>), ebml(0xA3, block(1, "VIDEO-1")), gps_block]
          second = [ebml(0xE7, <<1>>), gps_group, video_group, ebml(0xA3, block(2, "AUDIO-1"))]

          webm(
            IO.iodata_to_binary([
              ebml(0x1654AE6B, IO.iodata_to_binary([kept, entry])),
              cluster.(0x1F43B675, IO.iodata_to_binary(first)),
              cluster.(0x1F43B675, IO.iodata_to_binary(second))
            ])
          )
        end

        contents = build.(entry, gps_block, gps_group)
        stripped = strip_webm!(contents)

        assert stripped == build.(voided(entry), voided(gps_block), voided(gps_group))
        assert Webm.patches(reader(stripped), byte_size(stripped)) == {:ok, []}
      end
    end

    test "voids the checksum of a cluster it changes" do
      tracks = ebml(0x1654AE6B, track_entry(1, @webm_video) <> track_entry(3, @webm_subtitle))
      checksum = ebml(0xBF, <<0xDEADBEEF::32>>)
      cluster = ebml(0x1F43B675, checksum <> ebml(0xA3, block(3, "GPS-1")))

      assert strip_webm!(webm(tracks <> cluster)) =~ voided(checksum)
    end

    test "takes a removed track out of the seek index, and keeps the others" do
      tracks = ebml(0x1654AE6B, track_entry(1, @webm_video) <> track_entry(3, @webm_subtitle))
      position = fn track -> ebml(0xB7, ebml(0xF7, <<track>>) <> ebml(0xF1, <<9>>)) end
      point = fn positions -> ebml(0xBB, ebml(0xB3, <<7>>) <> positions) end

      build = fn both, only_gps ->
        webm(tracks <> ebml(0x1C53BB6B, point.(position.(1)) <> both <> only_gps))
      end

      contents =
        build.(point.(position.(1) <> position.(3)), point.(position.(3)))

      expected =
        build.(point.(position.(1) <> voided(position.(3))), voided(point.(position.(3))))

      entry = track_entry(3, @webm_subtitle)
      assert strip_webm!(contents) == String.replace(expected, entry, voided(entry))
    end

    test "leaves the clusters of a file with only picture and sound unread" do
      tracks = ebml(0x1654AE6B, track_entry(1, @webm_video) <> track_entry(2, @webm_audio))
      # Not a block a walk through the cluster would accept.
      cluster = ebml(0x1F43B675, ebml(0xA3, ""))
      contents = webm(tracks <> cluster)

      assert Webm.patches(reader(contents), byte_size(contents)) == {:ok, []}
    end

    test "finds blocks written ahead of the track they belong to" do
      cluster = ebml(0x1F43B675, ebml(0xA3, block(3, "GPS-1")))
      tracks = ebml(0x1654AE6B, track_entry(1, @webm_video) <> track_entry(3, @webm_subtitle))

      refute strip_webm!(webm(cluster <> tracks)) =~ "GPS"
    end

    test "a strip cut short at any point is finished by the next one" do
      tracks = ebml(0x1654AE6B, track_entry(1, @webm_video) <> track_entry(3, @webm_subtitle))
      blocks = ebml(0xA3, block(3, "GPS-1")) <> ebml(0xA3, block(3, "GPS-2"))
      contents = webm(tracks <> ebml(0x1F43B675, blocks))

      {:ok, patches} = Webm.patches(reader(contents), byte_size(contents))
      # A header and a run of zeros for each block, and for the track.
      assert length(patches) == 6

      # Between the two patches of one element its data is still there, inside a
      # Void nothing will look at again.
      for applied <- 0..4//2 do
        interrupted = apply_patches(contents, Enum.take(patches, applied))
        refute strip_webm!(interrupted) =~ "GPS", "after #{applied} patches"
      end
    end

    test "refuses what it cannot tell apart from a kept track, or cannot read" do
      video = track_entry(1, @webm_video)
      gps = track_entry(3, @webm_subtitle)
      cluster = &ebml(0x1F43B675, &1)

      for {tracks, clusters} <- [
            # One number for two tracks.
            {video <> track_entry(1, @webm_subtitle), cluster.(ebml(0xA3, block(1, "VIDEO")))},
            # A block too short to name its track.
            {video <> gps, cluster.(ebml(0xA3, ""))},
            # A block that runs past the end of its cluster.
            {video <> gps,
             cluster.(<<0xA3, 0x90>> <> block(3, "GPS")) <> ebml(0xEC, "0123456789")},
            # Clusters inside a cluster.
            {video <> gps, cluster.(cluster.(ebml(0xA3, block(3, "GPS"))))},
            # A block of unknown size.
            {video <> gps, cluster.(ebml_unknown(0xA3, block(3, "GPS")))}
          ] do
        contents = webm(ebml(0x1654AE6B, tracks) <> clusters)
        assert Webm.patches(reader(contents), byte_size(contents)) == {:error, :malformed}
      end
    end
  end

  defp mp4_patches(tracks, opts \\ []) do
    contents = mp4_with_tracks(tracks, opts)
    Mp4.patches(reader(contents), byte_size(contents))
  end

  defp strip_mp4!(contents), do: strip!(Mp4, contents)
  defp strip_webm!(contents), do: strip!(Webm, contents)

  defp strip!(container, contents) do
    assert {:ok, patches} = container.patches(reader(contents), byte_size(contents))
    apply_patches(contents, patches)
  end

  defp apply_patches(contents, patches) do
    Enum.reduce(patches, contents, fn {position, change}, contents ->
      bytes = with {:zeros, length} <- change, do: :binary.copy(<<0>>, length)
      <<before::binary-size(^position), rest::binary>> = contents
      before <> bytes <> binary_part(rest, byte_size(bytes), byte_size(rest) - byte_size(bytes))
    end)
  end

  # What `contents` should become: every "GPS" sample zeroed, and the `nth`
  # track of its movie a `free` box of zeros.
  defp with_track_removed(contents, nth) do
    {moov_type, _length} = :binary.match(contents, "moov")
    <<size::32>> = binary_part(contents, moov_type - 4, 4)
    children = mp4_children(binary_part(contents, moov_type + 4, size - 8))
    {"trak", payload} = Enum.at(children, nth - 1)

    contents
    |> String.replace(
      mp4_box("trak", payload),
      mp4_box("free", :binary.copy(<<0>>, byte_size(payload)))
    )
    |> then(
      &Regex.replace(~r/GPS-\d+/, &1, fn sample -> :binary.copy(<<0>>, byte_size(sample)) end)
    )
  end

  defp one_byte_chunks(count) do
    mdat = mp4_box("mdat", "G")
    offset = byte_size(mp4([])) + 8

    stbl =
      mp4_box("stsc", <<0::32, 1::32, 1::32, 1::32, 1::32>>) <>
        mp4_box("stsz", <<0::32, 1::32, count::32>>) <>
        mp4_box("stco", <<0::32, count::32>> <> String.duplicate(<<offset::32>>, count))

    mdia =
      mp4_box("hdlr", <<0::64, "meta", 0::96, 0>>) <> mp4_box("minf", mp4_box("stbl", stbl))

    contents = mp4([mdat, mp4_box("moov", mp4_box("trak", mp4_box("mdia", mdia)))])
    Mp4.patches(reader(contents), byte_size(contents))
  end

  defp track_entry(number, type), do: ebml(0xAE, ebml(0xD7, <<number>>) <> ebml(0x83, <<type>>))

  # A block opens with its track's number, a time relative to the cluster's,
  # and flags.
  defp block(track, data), do: <<1::1, track::7, 0::16, 0x80, data::binary>>

  # The same element as an empty one of the same length, for sizes under 127.
  defp voided(element), do: ebml(0xEC, :binary.copy(<<0>>, byte_size(element) - 2))
end
