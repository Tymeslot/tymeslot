defmodule Tymeslot.Media.TranscoderFfmpegTest do
  @moduledoc """
  `Transcoder` against the real ffmpeg: every variant of a few tiny clips is
  encoded and read back, which a stand-in for ffmpeg (`TranscoderTest`)
  cannot do. Skipped where ffmpeg or ffprobe is not installed.
  """
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag :tmp_dir

  if Enum.any?(["ffmpeg", "ffprobe"], &(System.find_executable(&1) == nil)) do
    @moduletag skip: "needs ffmpeg and ffprobe"
  end

  alias Tymeslot.Media.Transcoder

  @width 64
  @height 36
  @frames 5

  # The magenta of a test chart's 75% bar, as an ordinary screen is sent it
  # (BT.709): its brightness and its two colour differences.
  @magenta {59, 191, 197}

  # How far a variant may be from it. An encode alone moves a colour by one or
  # two, and tone mapping leaves this one within six.
  @tolerance 6

  # The same magenta in each form of upload.
  for {name, pixel_format, colours, magenta} <- [
        {"an ordinary clip", "yuv420p", {"bt709", "bt709", "bt709"}, @magenta},
        {"a 10-bit clip", "yuv420p10le", {"bt709", "bt709", "bt709"}, {236, 764, 788}},
        {"a 4:4:4 clip", "yuv444p", {"bt709", "bt709", "bt709"}, @magenta},
        {"an HDR10 clip", "yuv420p10le", {"bt2020nc", "bt2020", "smpte2084"}, {352, 589, 585}},
        {"an HLG clip", "yuv420p10le", {"bt2020nc", "bt2020", "arib-std-b67"}, {341, 646, 633}}
      ] do
    test "#{name} becomes 8-bit 4:2:0 in every variant, its colour kept", %{tmp_dir: tmp_dir} do
      source =
        clip(
          tmp_dir,
          unquote(pixel_format),
          unquote(Macro.escape(colours)),
          unquote(Macro.escape(magenta))
        )

      for variant <- Transcoder.variant_definitions() do
        output = encode(source, variant)

        assert %{"pix_fmt" => "yuv420p", "width" => "64", "height" => "36"} = read = probe(output)
        assert read["color_transfer"] == "bt709"
        assert {read["codec_name"], read["profile"]} == expected_codec(variant.format)

        assert off_by(first_pixel(output), @magenta) <= @tolerance,
               "#{variant.suffix} shows #{inspect(first_pixel(output))}"
      end
    end
  end

  # Nothing says which colours the brightness belongs to, so ffmpeg cannot
  # tone map it.
  test "an HDR clip that does not name its colours is still encoded", %{tmp_dir: tmp_dir} do
    source =
      clip(tmp_dir, "yuv420p10le", {"unknown", "unknown", "smpte2084"}, {352, 589, 585})

    for variant <- Transcoder.variant_definitions() do
      assert %{"pix_fmt" => "yuv420p"} = source |> encode(variant) |> probe()
    end
  end

  defp expected_codec("mp4"), do: {"h264", "High"}
  defp expected_codec("webm"), do: {"vp9", "Profile 0"}

  # A clip of one colour, its samples written as they are and stored without
  # loss, so what it holds is what the test says.
  defp clip(dir, pixel_format, {matrix, primaries, transfer}, {y, u, v}) do
    raw = Path.join(dir, "upload.yuv")
    source = Path.join(dir, "upload.mp4")
    bits = if pixel_format =~ "10le", do: 16, else: 8
    chroma = if pixel_format =~ "444", do: @width * @height, else: div(@width * @height, 4)
    plane = &:binary.copy(<<&1::little-size(bits)>>, &2)

    frame = plane.(y, @width * @height) <> plane.(u, chroma) <> plane.(v, chroma)
    File.write!(raw, :binary.copy(frame, @frames))

    tags = "setparams=colorspace=#{matrix}:color_primaries=#{primaries}:color_trc=#{transfer}"

    run!(
      "ffmpeg",
      ~w(-v error -f rawvideo -r 5 -pix_fmt) ++
        [pixel_format, "-s", "#{@width}x#{@height}", "-i", raw, "-vf", tags] ++
        ~w(-c:v libx264 -preset ultrafast -qp 0) ++ [source]
    )

    source
  end

  defp encode(source, variant) do
    output = Path.rootname(source) <> variant.suffix
    opts = [codec: variant.codec, max_height: variant.max_height, format: variant.format]
    assert :ok = Transcoder.transcode(source, output, opts)
    output
  end

  # The stream's properties, each a `name=value` line.
  defp probe(path) do
    "ffprobe"
    |> run!(~w(-v error -select_streams v -show_streams -of default=noprint_wrappers=1) ++ [path])
    |> String.split("\n", trim: true)
    |> Map.new(&(&1 |> String.split("=", parts: 2) |> List.to_tuple()))
  end

  defp first_pixel(path) do
    raw = path <> ".yuv"

    run!(
      "ffmpeg",
      ["-v", "error", "-y", "-i", path] ++ ~w(-frames:v 1 -f rawvideo -pix_fmt yuv420p) ++ [raw]
    )

    frame = File.read!(raw)
    luma = @width * @height

    {:binary.at(frame, 0), :binary.at(frame, luma), :binary.at(frame, luma + div(luma, 4))}
  end

  defp off_by({y1, u1, v1}, {y2, u2, v2}),
    do: Enum.max([abs(y1 - y2), abs(u1 - u2), abs(v1 - v2)])

  defp run!(program, args) do
    assert {output, 0} = System.cmd(program, args, stderr_to_stdout: true, env: [])
    output
  end
end
