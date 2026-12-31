defmodule Tymeslot.Media.TranscoderTest do
  use ExUnit.Case, async: true

  @moduletag :workers

  alias Tymeslot.Media.Transcoder

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_system_env: 1]
  import Tymeslot.TestHelpers.Eventually

  describe "available?/0" do
    # Asserting that ffmpeg is simply present would test the machine running
    # the suite rather than Tymeslot: it holds on a developer's box and fails
    # on a CI runner, which ships no ffmpeg. Supplying the PATH makes both
    # answers reproducible anywhere, and still catches the mistake that
    # matters, a wrong executable name.
    @tag :tmp_dir
    test "finds ffmpeg on the PATH", %{tmp_dir: tmp_dir} do
      stub = Path.join(tmp_dir, "ffmpeg")
      File.write!(stub, "#!/bin/sh\nexit 0\n")
      File.chmod!(stub, 0o755)

      assert with_path(tmp_dir, &Transcoder.available?/0)
    end

    @tag :tmp_dir
    test "reports ffmpeg unavailable when the PATH holds no such executable", %{tmp_dir: tmp_dir} do
      refute with_path(tmp_dir, &Transcoder.available?/0)
    end
  end

  describe "variant_definitions/0" do
    test "makes a version for each screen a browser picks between, and no other" do
      # A browser plays the first `<source>` whose media query matches, so a
      # second version for a screen already covered is never played.
      assert Enum.map(Transcoder.variant_definitions(), &{&1.suffix, &1.media}) == [
               {"-desktop.webm", "(min-width: 1024px)"},
               {"-desktop.mp4", "(min-width: 1024px)"},
               {"-mobile.mp4", "(max-width: 1023px)"}
             ]
    end
  end

  describe "derive_variant_paths/1" do
    test "derives variant paths from original upload path" do
      paths = Transcoder.derive_variant_paths("/uploads/videos/abc123.mp4")

      assert paths == [
               "/uploads/videos/abc123-desktop.webm",
               "/uploads/videos/abc123-desktop.mp4",
               "/uploads/videos/abc123-mobile.mp4"
             ]
    end

    test "handles filenames with multiple dots" do
      paths = Transcoder.derive_variant_paths("/uploads/videos/my.file.name.mp4")

      assert paths == [
               "/uploads/videos/my.file.name-desktop.webm",
               "/uploads/videos/my.file.name-desktop.mp4",
               "/uploads/videos/my.file.name-mobile.mp4"
             ]
    end
  end

  describe "transcode/3 when the source is gone" do
    @variant [codec: "libx264", max_height: 1080, format: "mp4"]

    @tag :tmp_dir
    test "reports :source_missing rather than running ffmpeg", %{tmp_dir: tmp_dir} do
      # A stub that always fails: if the source check did not short-circuit, the
      # result would be the exit-status string this writes, not :source_missing.
      stub = Path.join(tmp_dir, "ffmpeg")
      File.write!(stub, "#!/bin/sh\nexit 3\n")
      File.chmod!(stub, 0o755)

      source = Path.join(tmp_dir, "never-written.mp4")
      output = Path.join(tmp_dir, "never-written-desktop.mp4")

      assert {:error, :source_missing} =
               with_path(tmp_dir, fn -> Transcoder.transcode(source, output, @variant) end)
    end

    @tag :tmp_dir
    test "reports :source_missing when the source vanishes mid-encode", %{tmp_dir: tmp_dir} do
      # The production race: the owner replaced the background video, the theme
      # cleanup deleted this source, and ffmpeg died part-way with a plain
      # non-zero exit. The reason must not be reported as an encode failure.
      source = Path.join(tmp_dir, "going-away.mp4")
      output = Path.join(tmp_dir, "going-away-desktop.mp4")
      File.write!(source, "not really a video")

      stub = Path.join(tmp_dir, "ffmpeg")
      File.write!(stub, "#!/bin/sh\n/bin/rm -f '#{source}'\nexit 254\n")
      File.chmod!(stub, 0o755)

      assert {:error, :source_missing} =
               with_path(tmp_dir, fn -> Transcoder.transcode(source, output, @variant) end)
    end

    @tag :tmp_dir
    test "still reports a genuine encode failure when the source survives", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "still-here.mp4")
      output = Path.join(tmp_dir, "still-here-desktop.mp4")
      File.write!(source, "not really a video")

      stub = Path.join(tmp_dir, "ffmpeg")
      File.write!(stub, "#!/bin/sh\nexit 3\n")
      File.chmod!(stub, 0o755)

      assert {:error, "ffmpeg exited with status 3"} =
               with_path(tmp_dir, fn -> Transcoder.transcode(source, output, @variant) end)
    end
  end

  describe "transcode/3 with frames too large to decode" do
    @tag :tmp_dir
    test "reports :frame_too_large, which no retry can fix", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "huge.mp4")
      File.write!(source, "video")

      # What ffmpeg writes, and the status it exits with, for a frame over
      # `-max_pixels`.
      stub = Path.join(tmp_dir, "ffmpeg")

      File.write!(stub, """
      #!/bin/sh
      echo "[IMGUTILS @ 0x7ffc] Picture size 12000x12000 exceeds specified max pixel count 36000000, see the documentation if you wish to increase it" >&2
      echo "Error while opening decoder: Invalid argument" >&2
      exit 234
      """)

      File.chmod!(stub, 0o755)
      variant = [codec: "libx264", max_height: 1080, format: "mp4"]

      assert {:error, :frame_too_large} =
               with_path(tmp_dir, fn ->
                 Transcoder.transcode(source, Path.join(tmp_dir, "huge-desktop.mp4"), variant)
               end)
    end
  end

  describe "transcode/3 arguments" do
    # An ffmpeg that adds the arguments of each run to a file, one per line,
    # with a line of dashes after each run.
    defp recorded_runs(tmp_dir, variant) do
      source = Path.join(tmp_dir, "upload.mp4")
      File.write!(source, "video")
      stub = Path.join(tmp_dir, "ffmpeg")

      File.write!(
        stub,
        "#!/bin/sh\n{ for arg in \"$@\"; do echo \"$arg\"; done; echo ------; } >> \"$0.args\"\n"
      )

      File.chmod!(stub, 0o755)
      output = Path.join(tmp_dir, "upload-desktop.mp4")
      assert :ok = with_path(tmp_dir, fn -> Transcoder.transcode(source, output, variant) end)

      (stub <> ".args")
      |> File.read!()
      |> String.split("------\n", trim: true)
      |> Enum.map(&String.split(&1, "\n", trim: true))
    end

    @tag :tmp_dir
    test "bounds what ffmpeg decodes, in the length probe as in the encode", %{tmp_dir: tmp_dir} do
      variant = [codec: "libx264", max_height: 1080, format: "mp4"]
      assert [_probe, _encode] = runs = recorded_runs(tmp_dir, variant)

      for args <- runs do
        # Only options ahead of `-i` apply to the input.
        {input_options, ["-i" | _rest]} = Enum.split_while(args, &(&1 != "-i"))
        pairs = Enum.chunk_every(input_options, 2, 1, :discard)
        assert ["-max_pixels", "36000000"] in pairs
        assert ["-threads", "4"] in pairs
      end
    end

    @tag :tmp_dir
    test "bounds the variant's width as well as its height", %{tmp_dir: tmp_dir} do
      variant = [codec: "libx264", max_height: 720, format: "mp4"]
      [_probe, encode] = recorded_runs(tmp_dir, variant)

      assert ["-vf", scale] = encode |> Enum.drop_while(&(&1 != "-vf")) |> Enum.take(2)
      assert scale =~ "scale='min(2880,iw)':'min(720,ih)':force_original_aspect_ratio=decrease"
    end

    @tag :tmp_dir
    test "tells ffmpeg not to copy the source's metadata into the variant", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "upload.mp4")
      output = Path.join(tmp_dir, "upload-desktop.mp4")
      File.write!(source, "video")

      # Records one argument per line beside itself, so the assertion sees them
      # as ffmpeg would. `$0` rather than an interpolated path: the test's
      # tmp_dir is named after the test, apostrophe included.
      stub = Path.join(tmp_dir, "ffmpeg")
      args_file = stub <> ".args"
      File.write!(stub, "#!/bin/sh\nfor arg in \"$@\"; do echo \"$arg\"; done > \"$0.args\"\n")
      File.chmod!(stub, 0o755)

      variant = [codec: "libx264", max_height: 1080, format: "mp4"]
      assert :ok = with_path(tmp_dir, fn -> Transcoder.transcode(source, output, variant) end)

      args = args_file |> File.read!() |> String.split("\n", trim: true)
      assert ["-map_metadata", "-1"] in Enum.chunk_every(args, 2, 1, :discard)
      assert ["-map_chapters", "-1"] in Enum.chunk_every(args, 2, 1, :discard)
      assert "-nostdin" in args
    end

    @tag :tmp_dir
    test "encodes the picture alone, leaving a camera's subtitle and data tracks behind", %{
      tmp_dir: tmp_dir
    } do
      variant = [codec: "libvpx-vp9", max_height: 1080, format: "webm"]
      [_probe, encode] = recorded_runs(tmp_dir, variant)

      # Only options after `-i` apply to the output.
      [_source | output_options] = encode |> Enum.drop_while(&(&1 != "-i")) |> tl()
      assert ["-map", "0:v:0"] in Enum.chunk_every(output_options, 2, 1, :discard)
      assert Enum.count(output_options, &(&1 == "-map")) == 1
      assert Enum.filter(output_options, &(&1 in ["-an", "-sn", "-dn"])) == ["-an", "-sn", "-dn"]
    end
  end

  describe "transcode/3 of HDR footage with an ffmpeg that cannot tone map" do
    @tag :tmp_dir
    test "encodes it as it is rather than not at all", %{tmp_dir: tmp_dir} do
      # Describes an HDR source when probed, and refuses the filter as a build
      # without the zimg library does. `$0` for the same reason as above.
      stub = Path.join(tmp_dir, "ffmpeg")

      File.write!(stub, """
      #!/bin/sh
      echo "$*" >> "$0.runs"
      case " $* " in
        *zscale*)
          echo "[AVFilterGraph @ 0x5581] No such filter: 'zscale'" >&2
          exit 8 ;;
        *" -y "*) exit 0 ;;
      esac
      echo "  Stream #0:0[0x1](und): Video: hevc (Main 10) (hvc1 / 0x31637668), yuv420p10le(tv, bt2020nc/bt2020/arib-std-b67), 1920x1080" >&2
      exit 1
      """)

      File.chmod!(stub, 0o755)
      source = Path.join(tmp_dir, "upload.mov")
      File.write!(source, "video")
      variant = [codec: "libx264", max_height: 1080, format: "mp4"]

      assert :ok =
               with_path(tmp_dir, fn ->
                 Transcoder.transcode(source, Path.join(tmp_dir, "out.mp4"), variant)
               end)

      assert [_probe, mapped, plain] =
               (stub <> ".runs") |> File.read!() |> String.split("\n", trim: true)

      assert mapped =~ "tonemap"
      refute plain =~ "zscale"
      assert plain =~ "-pix_fmt yuv420p"
    end
  end

  describe "transcode/3 with an ffmpeg that never finishes" do
    @tag :tmp_dir
    test "kills it once the timeout passes and reports :timeout", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "stalls.mp4")
      output = Path.join(tmp_dir, "stalls-desktop.mp4")
      File.write!(source, "video")

      # Answers the probe, which names no output to overwrite (`-y`). Asked to
      # encode, it records its pid beside itself, then becomes a process that
      # would outlast the test by far. `$0` for the same reason as above.
      stub = Path.join(tmp_dir, "ffmpeg")

      File.write!(stub, """
      #!/bin/sh
      case " $* " in *" -y "*) ;; *) exit 1 ;; esac
      echo $$ > "$0.pid"
      exec /bin/sleep 60
      """)

      File.chmod!(stub, 0o755)

      # Long enough for the stub to have forked and written its pid before it
      # is killed, on a loaded machine too.
      variant = [codec: "libx264", max_height: 1080, format: "mp4", timeout: 3_000]

      assert {:error, :timeout} =
               with_path(tmp_dir, fn -> Transcoder.transcode(source, output, variant) end)

      os_pid = (stub <> ".pid") |> File.read!() |> String.trim()

      # Gone, not merely abandoned: `kill -0` fails once the process no
      # longer exists (after the port's helper has reaped it).
      eventually(fn -> not os_process_alive?(os_pid) end,
        message: "ffmpeg (pid #{os_pid}) is still running after the timeout"
      )
    end
  end

  describe "variant_timeout/1" do
    # An ffmpeg that describes its input as the real one does when given no
    # output: on stderr, then a non-zero exit.
    defp probe_stub(tmp_dir, duration) do
      stub = Path.join(tmp_dir, "ffmpeg")

      File.write!(stub, """
      #!/bin/sh
      echo "Input #0, mov,mp4,m4a,3gp,3g2,mj2, from 'upload.mp4':" >&2
      echo "  Duration: #{duration}, start: 0.000000, bitrate: 1046 kb/s" >&2
      echo "At least one output file must be specified" >&2
      exit 1
      """)

      File.chmod!(stub, 0o755)
      source = Path.join(tmp_dir, "upload.mp4")
      File.write!(source, "video")
      source
    end

    @tag :tmp_dir
    test "is ten times the source's length", %{tmp_dir: tmp_dir} do
      source = probe_stub(tmp_dir, "00:06:00.00")

      assert with_path(tmp_dir, fn -> Transcoder.variant_timeout(source) end) ==
               :timer.minutes(60)
    end

    @tag :tmp_dir
    test "gives a short clip the 45-minute floor", %{tmp_dir: tmp_dir} do
      source = probe_stub(tmp_dir, "00:00:30.50")

      assert with_path(tmp_dir, fn -> Transcoder.variant_timeout(source) end) ==
               :timer.minutes(45)
    end

    @tag :tmp_dir
    test "stops at the ceiling for a long clip", %{tmp_dir: tmp_dir} do
      source = probe_stub(tmp_dir, "02:00:00.00")

      assert with_path(tmp_dir, fn -> Transcoder.variant_timeout(source) end) ==
               Transcoder.max_variant_timeout()

      assert Transcoder.max_variant_timeout() == :timer.minutes(70)
    end

    @tag :tmp_dir
    test "gives a source whose length cannot be read the floor", %{tmp_dir: tmp_dir} do
      source = probe_stub(tmp_dir, "N/A")

      assert with_path(tmp_dir, fn -> Transcoder.variant_timeout(source) end) ==
               :timer.minutes(45)
    end
  end

  defp os_process_alive?(os_pid) do
    {_output, status} =
      System.cmd("/bin/sh", ["-c", "kill -0 #{os_pid}"], stderr_to_stdout: true, env: [])

    status == 0
  end

  # Runs `fun` looking executables up in `dir` alone.
  defp with_path(dir, fun) do
    with_scoped_system_env(%{"PATH" => dir})
    fun.()
  end
end
