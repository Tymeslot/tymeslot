defmodule Tymeslot.Media.ImageMetadataTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  alias Tymeslot.Integrations.Shared.Lock
  alias Tymeslot.Media.ImageMetadata
  alias Tymeslot.Test.MediaFixtures
  alias Vix.Vips.Image, as: VipsImage
  alias Vix.Vips.Operation

  # The JPEG standard's (Annex K) luminance quantisation table, which
  # libjpeg scales by the quality setting.
  @annex_k_luminance [
    16,
    11,
    10,
    16,
    24,
    40,
    51,
    61,
    12,
    12,
    14,
    19,
    26,
    58,
    60,
    55,
    14,
    13,
    16,
    24,
    40,
    57,
    69,
    56,
    14,
    17,
    22,
    29,
    51,
    87,
    80,
    62,
    18,
    22,
    37,
    56,
    68,
    109,
    103,
    77,
    24,
    35,
    55,
    64,
    81,
    104,
    113,
    92,
    49,
    64,
    78,
    87,
    103,
    121,
    120,
    101,
    72,
    92,
    95,
    98,
    112,
    100,
    103,
    99
  ]

  @tag :tmp_dir
  test "removes the GPS location and device details from a phone JPEG", %{tmp_dir: tmp_dir} do
    source = MediaFixtures.path("gps_portrait.jpg")
    dest = Path.join(tmp_dir, "avatar.jpg")

    assert "exif-ifd3-GPSLatitude" in MediaFixtures.image_metadata_fields(File.read!(source))

    assert :ok = ImageMetadata.strip(source, dest, ".jpg")

    assert MediaFixtures.image_metadata_fields(File.read!(dest)) == []
    stored = File.read!(dest)
    refute stored =~ "Model-X"
    refute stored =~ "SN12345"
  end

  @tag :tmp_dir
  test "turns a portrait photo upright before dropping its orientation", %{tmp_dir: tmp_dir} do
    dest = Path.join(tmp_dir, "avatar.jpg")

    assert :ok = ImageMetadata.strip(MediaFixtures.path("gps_portrait.jpg"), dest, ".jpg")

    # Stored 32x16 with EXIF Orientation 6: displayed, and now stored, 16x32.
    assert MediaFixtures.image_dimensions(File.read!(dest)) == {16, 32}
  end

  @tag :tmp_dir
  test "removes EXIF from a WebP", %{tmp_dir: tmp_dir} do
    dest = Path.join(tmp_dir, "background.webp")

    assert :ok = ImageMetadata.strip(MediaFixtures.path("gps.webp"), dest, ".webp")

    assert MediaFixtures.image_metadata_fields(File.read!(dest)) == []
    refute File.read!(dest) =~ "Model-X"
    assert MediaFixtures.image_dimensions(File.read!(dest)) == {32, 16}
  end

  @tag :tmp_dir
  test "removes EXIF, XMP and text chunks from a PNG", %{tmp_dir: tmp_dir} do
    dest = Path.join(tmp_dir, "avatar.png")

    assert :ok = ImageMetadata.strip(MediaFixtures.path("gps.png"), dest, ".png")

    assert MediaFixtures.image_metadata_fields(File.read!(dest)) == []
    stored = File.read!(dest)
    refute stored =~ "secret comment"
    refute stored =~ "Someone"
  end

  for name <- ~w(animated.gif animated.webp) do
    @tag :tmp_dir
    test "keeps every frame of #{name} and drops its metadata", %{tmp_dir: tmp_dir} do
      name = unquote(name)
      dest = Path.join(tmp_dir, name)

      assert :ok = ImageMetadata.strip(MediaFixtures.path(name), dest, Path.extname(name))

      {:ok, image} = VipsImage.new_from_buffer(File.read!(dest), n: -1)
      assert {:ok, 3} = VipsImage.header_value(image, "n-pages")
      assert {:ok, 8} = VipsImage.header_value(image, "page-height")
      stored = File.read!(dest)
      refute stored =~ "secret comment"
      refute stored =~ "Someone"
    end
  end

  @tag :tmp_dir
  test "keeps the ICC colour profile", %{tmp_dir: tmp_dir} do
    source = Path.join(tmp_dir, "p3.jpg")
    dest = Path.join(tmp_dir, "stored.jpg")
    {:ok, black} = Operation.black(4, 4, bands: 3)
    {:ok, red} = Operation.linear(black, [1.0], [255.0, 0.0, 0.0])
    :ok = VipsImage.write_to_file(red, source, profile: "p3")

    assert :ok = ImageMetadata.strip(source, dest, ".jpg")

    {:ok, stored} = VipsImage.new_from_buffer(File.read!(dest))
    assert {:ok, profile} = VipsImage.header_value(stored, "icc-profile-data")
    assert byte_size(profile) > 0
  end

  @tag :tmp_dir
  test "rewrites the file in place when source and destination are the same", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "upload")
    File.cp!(MediaFixtures.path("gps.webp"), path)

    assert :ok = ImageMetadata.strip(path, path, ".webp")

    assert MediaFixtures.image_metadata_fields(File.read!(path)) == []
    assert File.ls!(tmp_dir) == ["upload"]
  end

  # The stripped image is written beside the destination and renamed over it,
  # so a reader never sees a half-written file. Renaming needs no write
  # permission on the old file; writing into it does.
  @tag :tmp_dir
  test "replaces the destination whole rather than writing into it", %{tmp_dir: tmp_dir} do
    dest = Path.join(tmp_dir, "avatar.webp")
    File.write!(dest, "current")
    File.chmod!(dest, 0o400)

    assert :ok = ImageMetadata.strip(MediaFixtures.path("gps.webp"), dest, ".webp")

    assert MediaFixtures.image_metadata_fields(File.read!(dest)) == []
    assert File.ls!(tmp_dir) == ["avatar.webp"]
  end

  @tag :tmp_dir
  test "a write that fails part-way leaves no partial file and the destination untouched",
       %{tmp_dir: tmp_dir} do
    # The stripped image is written, then cannot replace a directory.
    dest = Path.join(tmp_dir, "avatar.webp")
    File.mkdir_p!(Path.join(dest, "kept"))

    assert {:error, _reason} = ImageMetadata.strip(MediaFixtures.path("gps.webp"), dest, ".webp")

    assert File.ls!(tmp_dir) == ["avatar.webp"]
    assert File.ls!(dest) == ["kept"]
  end

  @tag :tmp_dir
  test "encodes in the format the extension names", %{tmp_dir: tmp_dir} do
    dest = Path.join(tmp_dir, "avatar.png")

    assert :ok = ImageMetadata.strip(MediaFixtures.path("gps_portrait.jpg"), dest, ".PNG")

    assert <<0x89, "PNG", _rest::binary>> = File.read!(dest)
  end

  @tag :tmp_dir
  test "refuses a file that only looks like an image", %{tmp_dir: tmp_dir} do
    source = Path.join(tmp_dir, "fake.gif")
    dest = Path.join(tmp_dir, "stored.gif")
    File.write!(source, "GIF89a" <> "not really an image")

    assert {:error, :invalid_image_format} = ImageMetadata.strip(source, dest, ".gif")
    refute File.exists?(dest)
  end

  @tag :tmp_dir
  test "refuses an image whose declared canvas would exhaust memory", %{tmp_dir: tmp_dir} do
    source = Path.join(tmp_dir, "bomb.png")
    dest = Path.join(tmp_dir, "stored.png")
    File.write!(source, MediaFixtures.png_declaring(20_000, 20_000))

    assert {:error, {:image_too_large, %{pixels: 400_000_000, max_pixels: 40_000_000}}} =
             ImageMetadata.strip(source, dest, ".png")

    refute File.exists?(dest)
  end

  @tag :tmp_dir
  test "refuses an extension no encoder handles", %{tmp_dir: tmp_dir} do
    dest = Path.join(tmp_dir, "stored.txt")

    assert {:error, :invalid_image_format} =
             ImageMetadata.strip(MediaFixtures.path("gps.webp"), dest, ".txt")

    assert File.ls!(tmp_dir) == []
  end

  describe "keeping the upload's quality" do
    @tag :tmp_dir
    test "writes a JPEG at quality 90 rather than the encoder's default 75", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "photo.jpg")
      dest = Path.join(tmp_dir, "stored.jpg")
      :ok = VipsImage.write_to_file(noise(64, 64), source <> "[Q=95]")

      assert :ok = ImageMetadata.strip(source, dest, ".jpg")

      assert Enum.sort(luminance_table(File.read!(dest))) == Enum.sort(scaled_luminance(90))
    end

    @tag :tmp_dir
    test "re-encodes a lossy WebP closer to the original than the default quality would",
         %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "photo.webp")
      dest = Path.join(tmp_dir, "stored.webp")
      {:ok, original} = VipsImage.write_to_buffer(noise(64, 64), ".webp", Q: 95)
      File.write!(source, original)
      {:ok, at_default} = VipsImage.write_to_buffer(decode(original), ".webp")

      assert :ok = ImageMetadata.strip(source, dest, ".webp")

      stored = File.read!(dest)
      assert lossy_webp?(stored)
      assert mean_difference(stored, original) < mean_difference(at_default, original)
    end

    @tag :tmp_dir
    test "keeps a lossless WebP lossless, pixel for pixel", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "graphic.webp")
      dest = Path.join(tmp_dir, "stored.webp")
      {:ok, original} = VipsImage.write_to_buffer(noise(64, 64), ".webp", lossless: true)
      File.write!(source, original)

      assert :ok = ImageMetadata.strip(source, dest, ".webp")

      stored = File.read!(dest)
      refute lossy_webp?(stored)
      assert max_difference(stored, original) == 0.0
    end

    @tag :tmp_dir
    test "keeps every frame of a lossless animated WebP lossless", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "animated.webp")
      dest = Path.join(tmp_dir, "stored.webp")
      {:ok, frames} = VipsImage.new_from_buffer(MediaFixtures.read!("animated.webp"), n: -1)
      {:ok, original} = VipsImage.write_to_buffer(frames, ".webp", lossless: true)
      File.write!(source, original)

      assert :ok = ImageMetadata.strip(source, dest, ".webp")

      stored = File.read!(dest)
      assert stored =~ "ANMF"
      refute lossy_webp?(stored)
    end

    @tag :tmp_dir
    test "keeps a palette PNG a palette PNG, pixel for pixel", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "logo.png")
      dest = Path.join(tmp_dir, "stored.png")
      {:ok, original} = VipsImage.write_to_buffer(noise(64, 64), ".png", palette: true)
      File.write!(source, original)
      assert png_colour_type(original) == :palette

      assert :ok = ImageMetadata.strip(source, dest, ".png")

      stored = File.read!(dest)
      assert png_colour_type(stored) == :palette
      assert max_difference(stored, original) == 0.0
    end

    @tag :tmp_dir
    test "keeps a truecolour PNG truecolour", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "photo.png")
      dest = Path.join(tmp_dir, "stored.png")
      :ok = VipsImage.write_to_file(noise(64, 64), source)

      assert :ok = ImageMetadata.strip(source, dest, ".png")

      stored = File.read!(dest)
      assert png_colour_type(stored) == :truecolour
      assert max_difference(stored, File.read!(source)) == 0.0
    end

    @tag :tmp_dir
    test "keeps the colours of a GIF exactly", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "photo.gif")
      dest = Path.join(tmp_dir, "stored.gif")
      :ok = VipsImage.write_to_file(noise(64, 64), source)

      assert :ok = ImageMetadata.strip(source, dest, ".gif")

      assert max_difference(File.read!(dest), File.read!(source)) == 0.0
    end
  end

  describe "bounding memory" do
    @tag :tmp_dir
    test "refuses any image above 40 megapixels", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "large.png")
      File.write!(source, MediaFixtures.png_declaring(8000, 5001))

      assert {:error, {:image_too_large, %{pixels: 40_008_000, max_pixels: 40_000_000}}} =
               ImageMetadata.strip(source, Path.join(tmp_dir, "stored.png"), ".png")
    end

    @tag :tmp_dir
    test "refuses a WebP above 16 megapixels that another format could store",
         %{tmp_dir: tmp_dir} do
      # 4100 x 4100 is 16.8 megapixels: over the WebP bound, under the general one.
      {:ok, black} = Operation.black(4100, 4100, bands: 3)
      webp = Path.join(tmp_dir, "large.webp")
      png = Path.join(tmp_dir, "large.png")
      :ok = VipsImage.write_to_file(black, webp)
      :ok = VipsImage.write_to_file(black, png)

      too_large = {:image_too_large, %{pixels: 16_810_000, max_pixels: 16_000_000}}

      assert {:error, ^too_large} =
               ImageMetadata.strip(webp, Path.join(tmp_dir, "stored.webp"), ".webp")

      assert {:error, ^too_large} =
               ImageMetadata.strip(png, Path.join(tmp_dir, "stored.webp"), ".webp")

      assert :ok = ImageMetadata.strip(png, Path.join(tmp_dir, "stored.png"), ".png")
    end

    # Frames of a single pixel stay far below the pixel bounds however many
    # there are, and each costs time.
    @tag :tmp_dir
    test "refuses an animation of more than 5,000 frames", %{tmp_dir: tmp_dir} do
      for {extension, animation} <- [{".gif", &gif_of/1}, {".webp", &webp_of/1}] do
        source = Path.join(tmp_dir, "animation#{extension}")
        dest = Path.join(tmp_dir, "stored#{extension}")

        File.write!(source, animation.(5_000))
        assert ImageMetadata.strip(source, dest, extension) == :ok, extension

        File.write!(source, animation.(5_001))

        assert ImageMetadata.strip(source, dest, extension) == {:error, :invalid_image_format},
               extension
      end
    end

    @tag :tmp_dir
    test "waits for a strip already running on this node", %{tmp_dir: tmp_dir} do
      source = MediaFixtures.path("gps.png")
      dest = Path.join(tmp_dir, "stored.png")
      test_pid = self()

      Lock.with_lock(
        {:image_metadata, :strip},
        fn ->
          Task.start(fn ->
            send(test_pid, {:stripped, ImageMetadata.strip(source, dest, ".png")})
          end)

          refute_receive {:stripped, _result}, 500
          refute File.exists?(dest)
        end,
        mode: :blocking
      )

      assert_receive {:stripped, :ok}, 5_000
      assert File.exists?(dest)
    end
  end

  # A GIF of `count` frames of one pixel each.
  defp gif_of(count) do
    frame = <<0x2C, 0::32, 1::little-16, 1::little-16, 0, 2, 2, 0x44, 1, 0>>

    <<"GIF89a", 1::little-16, 1::little-16, 0x80, 0, 0, 0, 0, 0, 255, 255, 255>> <>
      String.duplicate(frame, count) <> ";"
  end

  # An animated WebP of `count` frames of one pixel each.
  defp webp_of(count) do
    {:ok, pixel} = Operation.black(1, 1, bands: 3)
    {:ok, still} = VipsImage.write_to_buffer(pixel, ".webp", lossless: true, keep: [])
    <<"RIFF", _size::32, "WEBP", image::binary>> = still

    # Offset, size less one and duration, 24 bits each, then the flags.
    frame = webp_chunk("ANMF", <<0::24, 0::24, 0::24, 0::24, 10::little-24, 0, image::binary>>)

    body =
      "WEBP" <>
        webp_chunk("VP8X", <<0x02, 0::24, 0::24, 0::24>>) <>
        webp_chunk("ANIM", <<0::48>>) <> String.duplicate(frame, count)

    <<"RIFF", byte_size(body)::little-32, body::binary>>
  end

  defp webp_chunk(fourcc, data) do
    padding = String.duplicate(<<0>>, rem(byte_size(data), 2))
    <<fourcc::binary, byte_size(data)::little-32, data::binary, padding::binary>>
  end

  describe "metadata?/1" do
    @tag :tmp_dir
    test "is true for a file carrying metadata and false once stripped", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "avatar.jpg")
      File.cp!(MediaFixtures.path("gps_portrait.jpg"), path)

      assert {:ok, true} = ImageMetadata.metadata?(path)
      :ok = ImageMetadata.strip(path, path, ".jpg")
      assert {:ok, false} = ImageMetadata.metadata?(path)
    end

    @tag :tmp_dir
    test "is false for an image with nothing to remove", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "clean.png")
      File.write!(path, MediaFixtures.png())

      assert {:ok, false} = ImageMetadata.metadata?(path)
    end

    @tag :tmp_dir
    test "reports a file that is not an image", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "fake.jpg")
      File.write!(path, "not an image")

      assert {:error, :invalid_image_format} = ImageMetadata.metadata?(path)
    end
  end

  # Deterministic three-band noise: hard to compress, so any loss of quality
  # in an encoder shows in the decoded pixels.
  defp noise(width, height) do
    bands =
      for seed <- 1..3 do
        {:ok, band} = Operation.gaussnoise(width, height, sigma: 40.0, seed: seed)
        band
      end

    {:ok, joined} = Operation.bandjoin(bands)
    {:ok, pixels} = Operation.cast(joined, :VIPS_FORMAT_UCHAR)
    {:ok, image} = Operation.copy(pixels, interpretation: :VIPS_INTERPRETATION_sRGB)
    image
  end

  defp decode(contents) do
    {:ok, image} = VipsImage.new_from_buffer(contents, n: -1)
    image
  end

  defp max_difference(a, b) do
    {:ok, {max, _position}} = a |> absolute_difference(b) |> Operation.max()
    max
  end

  defp mean_difference(a, b) do
    {:ok, mean} = a |> absolute_difference(b) |> Operation.avg()
    mean
  end

  defp absolute_difference(a, b) do
    {:ok, difference} = Operation.subtract(decode(a), decode(b))
    {:ok, absolute} = Operation.abs(difference)
    absolute
  end

  # Lossy WebP image data is held in `VP8 ` chunks, lossless in `VP8L`.
  defp lossy_webp?(<<"RIFF", _size::binary-4, "WEBP", _chunks::binary>> = contents),
    do: contents =~ "VP8 "

  # The first quantisation table of a JPEG, which for a colour image is the
  # luminance one, found by walking the segments before the image data.
  defp luminance_table(<<0xFF, 0xD8, segments::binary>>), do: find_dqt(segments)

  defp find_dqt(<<0xFF, 0xDB, _length::16, 0, table::binary-64, _rest::binary>>),
    do: :binary.bin_to_list(table)

  defp find_dqt(<<0xFF, _marker, length::16, rest::binary>>),
    do: find_dqt(binary_part(rest, length - 2, byte_size(rest) - length + 2))

  # libjpeg's scaling of the standard table for a quality of 50 or more.
  defp scaled_luminance(quality) do
    scale = 200 - 2 * quality
    Enum.map(@annex_k_luminance, &(div(&1 * scale + 50, 100) |> max(1) |> min(255)))
  end

  defp png_colour_type(
         <<_signature::binary-8, _length::32, "IHDR", _size::binary-8, _depth, colour_type,
           _rest::binary>>
       ) do
    case colour_type do
      3 -> :palette
      type when type in [2, 6] -> :truecolour
    end
  end

  describe "extension/1" do
    test "names each accepted format after its bytes, whatever the file is called" do
      cases = [
        {"gps_portrait.jpg", ".jpg"},
        {"gps.png", ".png"},
        {"animated.gif", ".gif"},
        {"gps.webp", ".webp"}
      ]

      for {fixture, expected} <- cases do
        mislabelled = rename_to(MediaFixtures.temp_copy!(fixture), ".bin")
        assert ImageMetadata.extension(mislabelled) == {:ok, expected}, fixture
      end
    end

    test "refuses a file that is not an accepted image" do
      path = Path.join(System.tmp_dir!(), "not_image_#{System.unique_integer([:positive])}")
      File.write!(path, "<svg xmlns='http://www.w3.org/2000/svg'/>")
      on_exit(fn -> File.rm(path) end)

      assert ImageMetadata.extension(path) == {:error, :invalid_image_format}
    end

    test "refuses an empty or missing file" do
      path = Path.join(System.tmp_dir!(), "empty_#{System.unique_integer([:positive])}")
      File.write!(path, "")
      on_exit(fn -> File.rm(path) end)

      assert ImageMetadata.extension(path) == {:error, :invalid_image_format}
      assert ImageMetadata.extension(path <> "-missing") == {:error, :invalid_image_format}
    end
  end

  defp rename_to(path, extension) do
    renamed = Path.rootname(path) <> extension
    File.rename!(path, renamed)
    on_exit(fn -> File.rm(renamed) end)
    renamed
  end
end
