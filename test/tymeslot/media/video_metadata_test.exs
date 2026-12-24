defmodule Tymeslot.Media.VideoMetadataTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  alias Tymeslot.Integrations.Shared.Lock
  alias Tymeslot.Media.MediaValidator
  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Mp4
  alias Tymeslot.Media.VideoMetadata.Webm
  alias Tymeslot.Test.MediaFixtures

  describe "MP4" do
    test "removes the location, title and device details a phone records" do
      path = MediaFixtures.temp_copy!("gps.mp4")
      original = File.read!(path)

      for marker <- [<<0xA9, "xyz">>, "loci", "location.ISO6709", "Kitchen", "Model-X"] do
        assert original =~ marker
      end

      assert {:ok, :stripped} = VideoMetadata.strip(path)

      stripped = File.read!(path)

      for marker <- [<<0xA9, "xyz">>, "loci", "location.ISO6709", "Kitchen", "Model-X"] do
        refute stripped =~ marker
      end
    end

    test "zeroes the creation and modification times of the movie, track and media" do
      path = MediaFixtures.temp_copy!("gps.mp4")
      assert Enum.all?(header_times(File.read!(path)), &(&1 != 0))

      assert {:ok, :stripped} = VideoMetadata.strip(path)

      times = header_times(File.read!(path))
      assert length(times) == 6
      assert Enum.reject(times, &(&1 == 0)) == []
    end

    test "leaves the file the same size, with the media data untouched" do
      path = MediaFixtures.temp_copy!("gps.mp4")
      original = File.read!(path)

      assert {:ok, :stripped} = VideoMetadata.strip(path)

      stripped = File.read!(path)
      assert byte_size(stripped) == byte_size(original)
      assert box(stripped, "mdat") == box(original, "mdat")
      assert box(stripped, "stco") == box(original, "stco")
    end

    test "a second pass finds nothing left to remove and writes nothing" do
      path = MediaFixtures.temp_copy!("gps.mp4")
      assert {:ok, :stripped} = VideoMetadata.strip(path)
      once = File.read!(path)

      assert {:ok, :unchanged} = VideoMetadata.strip(path)
      assert File.read!(path) == once
    end

    @tag :tmp_dir
    test "handles a box with a 64-bit size", %{tmp_dir: tmp_dir} do
      udta = <<1::32, "udta", 16 + 8::64, "SECRET!!">>
      path = write!(tmp_dir, "large.mp4", mp4([mp4_box("moov", udta)]))

      assert {:ok, :stripped} = VideoMetadata.strip(path)

      stripped = File.read!(path)
      refute stripped =~ "SECRET"
      assert stripped =~ <<1::32, "free", 24::64>>
    end

    @tag :tmp_dir
    test "handles a final box whose size runs to the end of the file", %{tmp_dir: tmp_dir} do
      path = write!(tmp_dir, "open.mp4", mp4([<<0::32, "udta", "SECRET">>]))

      assert {:ok, :stripped} = VideoMetadata.strip(path)
      refute File.read!(path) =~ "SECRET"
    end

    @tag :tmp_dir
    test "refuses a file whose boxes overrun it, and leaves it untouched", %{tmp_dir: tmp_dir} do
      contents = mp4([<<100::32, "udta", "SECRET">>])
      path = write!(tmp_dir, "truncated.mp4", contents)

      assert {:error, :malformed} = VideoMetadata.strip(path)
      assert File.read!(path) == contents
    end
  end

  # QuickTime (`qt  ` brand) is the same box structure. An iPhone writes its
  # location twice: `©xyz` in the movie's user data, and the keyed
  # `com.apple.quicktime.location.ISO6709` in the movie's `meta`.
  describe "QuickTime" do
    @tag :tmp_dir
    test "removes the user-data and keyed location an iPhone records", %{tmp_dir: tmp_dir} do
      location = "+51.5074-000.1278+011.000/"
      key = "com.apple.quicktime.location.ISO6709"

      udta =
        mp4_box(
          "udta",
          mp4_box(<<0xA9, "xyz">>, <<byte_size(location)::16, 0::16, location::binary>>)
        )

      keys = mp4_box("keys", <<0::32, 1::32, 8 + byte_size(key)::32, "mdta", key::binary>>)

      ilst =
        mp4_box("ilst", mp4_box(<<1::32>>, mp4_box("data", <<1::32, 0::32, location::binary>>)))

      meta = mp4_box("meta", mp4_box("hdlr", <<0::64, "mdta", 0::96, 0>>) <> keys <> ilst)

      trak = mp4_box("trak", mp4_box("udta", mp4_box(<<0xA9, "mak">>, "Apple iPhone")))
      mdat = mp4_box("mdat", "FRAMES")

      contents =
        IO.iodata_to_binary([
          mp4_box("ftyp", "qt  " <> <<0::32>> <> "qt  "),
          mp4_box("moov", udta <> meta <> trak),
          mdat
        ])

      path = write!(tmp_dir, "iphone.mov", contents)

      assert MediaValidator.valid_video?(contents)
      assert VideoMetadata.extension(path) == {:ok, ".mp4"}
      assert {:ok, :stripped} = VideoMetadata.strip(path)

      stripped = File.read!(path)

      for marker <- [location, key, <<0xA9, "xyz">>, "Apple iPhone"] do
        refute stripped =~ marker, "#{inspect(marker)} survived"
      end

      assert byte_size(stripped) == byte_size(contents)
      assert stripped =~ mdat
    end
  end

  describe "WebM" do
    test "removes the location, title, device and date tags" do
      path = MediaFixtures.temp_copy!("gps.webm")
      original = File.read!(path)

      for marker <- ["51.5007", "Kitchen", "TestPhone", <<0x44, 0x61>>] do
        assert original =~ marker
      end

      assert {:ok, :stripped} = VideoMetadata.strip(path)

      stripped = File.read!(path)
      assert byte_size(stripped) == byte_size(original)

      for marker <- ["51.5007", "Kitchen", "TestPhone"] do
        refute stripped =~ marker
      end

      assert {:ok, :unchanged} = VideoMetadata.strip(path)
    end

    @tag :tmp_dir
    test "walks a recording whose segment and clusters have no size, as MediaRecorder writes",
         %{tmp_dir: tmp_dir} do
      cluster = ebml_unknown(0x1F43B675, ebml(0xE7, <<0>>) <> ebml(0xA3, "frame"))
      tags = ebml(0x1254C367, ebml(0x7373, "SECRET location"))
      segment = ebml_unknown(0x18538067, cluster <> cluster <> tags)
      contents = ebml(0x1A45DFA3, ebml(0x4282, "webm")) <> segment
      path = write!(tmp_dir, "recording.webm", contents)

      assert {:ok, :stripped} = VideoMetadata.strip(path)

      stripped = File.read!(path)
      refute stripped =~ "SECRET"
      assert byte_size(stripped) == byte_size(contents)
      # The frames before the tags are untouched.
      assert binary_part(stripped, 0, byte_size(contents) - byte_size(tags)) ==
               binary_part(contents, 0, byte_size(contents) - byte_size(tags))

      assert {:ok, :unchanged} = VideoMetadata.strip(path)
    end

    @tag :tmp_dir
    test "voids exactly the bytes of the element it replaces, whatever their length",
         %{tmp_dir: tmp_dir} do
      # A 2-byte Title is the smallest element voided; a 200-byte one needs a
      # two-byte size. Both must leave the next element exactly where it was.
      for title <- ["", String.duplicate("x", 200)] do
        info = ebml(0x1549A966, ebml(0x7BA9, title) <> ebml(0x4D80, "muxer"))
        contents = ebml(0x1A45DFA3, ebml(0x4282, "webm")) <> ebml(0x18538067, info)
        path = write!(tmp_dir, "title.webm", contents)

        assert {:ok, :stripped} = VideoMetadata.strip(path)

        stripped = File.read!(path)
        assert stripped =~ ebml(0x4D80, "muxer")
        assert {:ok, :unchanged} = VideoMetadata.strip(path)
      end
    end

    @tag :tmp_dir
    test "refuses a file whose elements overrun it", %{tmp_dir: tmp_dir} do
      contents = ebml(0x1A45DFA3, ebml(0x4282, "webm")) <> <<0x18, 0x53, 0x80, 0x67, 0x90>>
      path = write!(tmp_dir, "truncated.webm", contents)

      assert {:error, :malformed} = VideoMetadata.strip(path)
      assert File.read!(path) == contents
    end
  end

  # A structure is a few bytes long, so an upload within the size limit can
  # hold tens of millions, each costing memory or a read.
  describe "bounding a crafted file" do
    # The bounds are tested from memory. Each read or write of a file waits for
    # the scheduler, so tens of thousands of them take minutes on a busy machine.
    test "refuses a WebM with too many elements to remove" do
      at_bound = webm_of(ebml(0xBF, <<1::32>>), 20_000)
      assert {:ok, patches} = Webm.patches(reader(at_bound), byte_size(at_bound))
      # Two for each element: the header that voids it, and the zeros after.
      assert length(patches) == 40_000

      over = webm_of(ebml(0xBF, <<1::32>>), 20_001)
      assert Webm.patches(reader(over), byte_size(over)) == {:error, :too_many_elements}
    end

    test "refuses an MP4 with too many boxes to remove" do
      at_bound = mp4([String.duplicate(mp4_box("udta", ""), 20_000)])
      assert {:ok, patches} = Mp4.patches(reader(at_bound), byte_size(at_bound))
      # Two for each box: its new type, and the zeros over its payload.
      assert length(patches) == 40_000

      over = mp4([String.duplicate(mp4_box("udta", ""), 20_001)])
      assert Mp4.patches(reader(over), byte_size(over)) == {:error, :too_many_elements}
    end

    @tag :tmp_dir
    test "leaves a file refused part-way untouched, metadata found before that included",
         %{tmp_dir: tmp_dir} do
      overrunning_box = <<100::32, "free">>
      mp4 = mp4([mp4_box("udta", "SECRET"), overrunning_box])
      mp4_path = write!(tmp_dir, "refused.mp4", mp4)

      assert {:error, :malformed} = VideoMetadata.strip(mp4_path)
      assert File.read!(mp4_path) == mp4

      overrunning_element = <<0xEC, 0x90>>
      webm = webm_of(ebml(0xBF, <<1::32>>) <> overrunning_element, 1)
      webm_path = write!(tmp_dir, "refused.webm", webm)

      assert {:error, :malformed} = VideoMetadata.strip(webm_path)
      assert File.read!(webm_path) == webm
    end

    test "refuses more elements than any recording holds, even with nothing to remove" do
      assert Webm.patches(reader(webm_of(ebml(0xEC, ""), 1_000_000)), 2_000_017) == {:ok, []}

      contents = webm_of(ebml(0xEC, ""), 2_000_001)
      assert Webm.patches(reader(contents), byte_size(contents)) == {:error, :too_many_elements}
    end

    @tag :tmp_dir
    test "refuses an MP4 whose boxes nest deeper than the format's", %{tmp_dir: tmp_dir} do
      mdia = mp4_box("mdia", mp4_box("udta", "SECRET"))
      real = write!(tmp_dir, "real.mp4", mp4([mp4_box("moov", mp4_box("trak", mdia))]))

      deeper =
        write!(
          tmp_dir,
          "deeper.mp4",
          mp4([mp4_box("moov", mp4_box("moov", mp4_box("trak", mdia)))])
        )

      assert {:ok, :stripped} = VideoMetadata.strip(real)
      refute File.read!(real) =~ "SECRET"
      assert {:error, :malformed} = VideoMetadata.strip(deeper)
    end

    test "refuses an MP4 of more boxes than any video holds" do
      contents = mp4([String.duplicate(mp4_box("free", ""), 2_000_000)])
      assert Mp4.patches(reader(contents), byte_size(contents)) == {:error, :too_many_elements}
    end

    test "waits for a strip already running on this node" do
      path = MediaFixtures.temp_copy!("gps.mp4")
      original = File.read!(path)
      test_pid = self()

      Lock.with_lock(
        {:video_metadata, :strip},
        fn ->
          Task.start(fn -> send(test_pid, {:stripped, VideoMetadata.strip(path)}) end)

          refute_receive {:stripped, _result}, 500
          assert File.read!(path) == original
        end,
        mode: :blocking
      )

      assert_receive {:stripped, {:ok, :stripped}}, 5_000
    end
  end

  @tag :tmp_dir
  test "refuses a container it cannot strip", %{tmp_dir: tmp_dir} do
    contents = "RIFF" <> <<100::little-32>> <> "AVI LIST"
    path = write!(tmp_dir, "clip.avi", contents)

    assert {:error, :unsupported_container} = VideoMetadata.strip(path)
    assert File.read!(path) == contents
  end

  test "reports a file that does not exist" do
    assert {:error, :enoent} = VideoMetadata.strip("/nonexistent/clip.mp4")
  end

  defp write!(dir, name, contents) do
    path = Path.join(dir, name)
    File.write!(path, contents)
    path
  end

  defp reader(contents) do
    fn position, length ->
      case binary_part(contents, position, min(length, byte_size(contents) - position)) do
        "" -> :eof
        bytes -> {:ok, bytes}
      end
    end
  end

  # A WebM whose segment, of unknown size, holds `count` copies of `element`.
  defp webm_of(element, count),
    do:
      ebml(0x1A45DFA3, "") <>
        ebml_unknown(0x18538067, String.duplicate(element, count))

  defp mp4(boxes), do: IO.iodata_to_binary([mp4_box("ftyp", "isom") | boxes])
  defp mp4_box(type, payload), do: <<8 + byte_size(payload)::32, type::binary, payload::binary>>

  # The creation and modification times of every mvhd, tkhd and mdhd box.
  defp header_times(mp4) do
    for type <- ["mvhd", "tkhd", "mdhd"],
        {position, _length} <- :binary.matches(mp4, type),
        <<0, _flags::24, created::32, modified::32, _rest::binary>> <-
          [binary_part(mp4, position + 4, byte_size(mp4) - position - 4)],
        time <- [created, modified],
        do: time
  end

  defp box(mp4, type) do
    {position, _length} = :binary.match(mp4, type)
    <<size::32>> = binary_part(mp4, position - 4, 4)
    binary_part(mp4, position - 4, size)
  end

  # An element with its size in the fewest bytes, as most muxers write it.
  defp ebml(id, payload) do
    <<:binary.encode_unsigned(id)::binary, ebml_size(byte_size(payload))::binary,
      payload::binary>>
  end

  defp ebml_size(size) when size < 0x7F, do: <<1::1, size::7>>
  defp ebml_size(size) when size < 0x3FFF, do: <<1::2, size::14>>
  defp ebml_size(size), do: <<0x01, size::56>>

  defp ebml_unknown(id, payload),
    do: <<:binary.encode_unsigned(id)::binary, 0x01FFFFFFFFFFFFFF::64, payload::binary>>

  describe "extension/1" do
    test "names MP4 and WebM after their bytes, whatever the file is called" do
      assert VideoMetadata.extension(MediaFixtures.temp_copy!("gps.mp4")) == {:ok, ".mp4"}
      assert VideoMetadata.extension(MediaFixtures.temp_copy!("gps.webm")) == {:ok, ".webm"}
    end

    test "refuses any other container" do
      path = Path.join(System.tmp_dir!(), "avi_#{System.unique_integer([:positive])}.mp4")
      File.write!(path, "RIFF" <> <<100::little-32>> <> "AVI LIST")
      on_exit(fn -> File.rm(path) end)

      assert VideoMetadata.extension(path) == {:error, :unsupported_container}
    end

    test "returns the error for a missing file" do
      assert VideoMetadata.extension("/nonexistent/clip.mp4") == {:error, :enoent}
    end
  end
end
