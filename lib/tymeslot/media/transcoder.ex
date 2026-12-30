defmodule Tymeslot.Media.Transcoder do
  @moduledoc """
  Production video transcoder using ffmpeg.
  Generates responsive variants from uploaded video files.
  """

  @behaviour Tymeslot.Media.TranscoderBehaviour

  alias Tymeslot.AppEnv

  require Logger

  # How much of a failed run's ffmpeg output to keep in the log.
  @error_excerpt_chars 500

  # How much of ffmpeg's output a run holds on to while it encodes. The reason
  # for a failure is always the last thing written, and a long encode writes
  # a progress line every half second.
  @output_tail_bytes 16_384

  # How long one variant's encode may run before it is killed: the source's
  # length times `@encode_time_factor`, within the floor and ceiling below.
  # Generous on purpose: this bounds a stalled ffmpeg, not a slow one. VP9 is
  # the slow encoder, at about four times a 1080p clip's own length on a
  # 12-core box and several times that on a small self-hosted one, and a
  # 100 MB upload at a low bitrate holds many minutes of footage.
  @encode_time_factor 10
  @variant_timeout_floor :timer.minutes(45)

  # The ceiling keeps the whole job, every variant at its limit (see
  # `Workers.VideoTranscoder.timeout/1`), inside the five hours the Oban
  # lifeline allows a job before it runs it again (`ObanRescue`).
  @variant_timeout_ceiling :timer.minutes(70)

  # The largest frame ffmpeg may decode, in pixels: 8K (7680x4320) and no
  # more. A decoder holds many whole frames at once, so memory follows the
  # frame size and not the file size: a 424 KB clip of 12000x12000 frames
  # takes over 7 GB. Enforced by the decoder itself, on every frame, rather
  # than by trusting the size the container states.
  @max_frame_pixels 36_000_000

  # Each decoding thread holds frames of its own, and ffmpeg starts one per
  # core unless told otherwise.
  @decoder_threads 4

  @input_limits [
    "-max_pixels",
    Integer.to_string(@max_frame_pixels),
    "-threads",
    Integer.to_string(@decoder_threads)
  ]

  # What ffmpeg writes when a frame is over `-max_pixels`.
  @frame_too_large "exceeds specified max pixel count"

  # The widest variant, as a multiple of its height: enough for any screen
  # (32:9 is 3.6). The encoder's memory follows the size of the output, which
  # the height alone does not bound.
  @max_aspect_ratio 4

  # Reading what the source is takes ffmpeg a moment; a probe that takes
  # longer is not going to answer.
  @probe_timeout :timer.seconds(30)

  # What every variant is encoded in: 8 bits a sample and 4:2:0, the only form
  # of H.264 and VP9 a phone's decoder has to play. ffmpeg would otherwise keep
  # the source's own, such as the 10 bits a recent phone records in.
  @pixel_format "yuv420p"

  # Brings HDR footage into the range and colours of an ordinary screen
  # (BT.709), which a change of pixel format alone leaves pale and flat. 203
  # is the brightness of white in HDR footage, in nits (ITU-R BT.2408); taken
  # as the ordinary screen's white, it keeps most of the picture about as
  # bright as it was, and only the highlights are compressed.
  @tone_map Enum.join(
              [
                "zscale=t=linear:npl=203",
                "format=gbrpf32le",
                "zscale=p=bt709",
                "tonemap=mobius:desat=0",
                "zscale=t=bt709:m=bt709:r=tv"
              ],
              ","
            )

  @variant_definitions [
    %{
      suffix: "-desktop.webm",
      format: "webm",
      max_height: 1080,
      codec: "libvpx-vp9",
      type: "video/webm",
      media: "(min-width: 1024px)"
    },
    %{
      suffix: "-desktop.mp4",
      format: "mp4",
      max_height: 1080,
      codec: "libx264",
      type: "video/mp4",
      media: "(min-width: 1024px)"
    },
    %{
      suffix: "-mobile.mp4",
      format: "mp4",
      max_height: 720,
      codec: "libx264",
      type: "video/mp4",
      media: "(max-width: 1023px)"
    }
  ]

  @spec variant_definitions() :: [map()]
  def variant_definitions, do: @variant_definitions

  @doc """
  The longest any `transcode/3` call runs before ffmpeg is killed and it
  returns `{:error, :timeout}`, whatever the source's length.
  """
  @spec max_variant_timeout() :: pos_integer()
  def max_variant_timeout, do: @variant_timeout_ceiling

  @doc """
  How long `transcode/3` lets ffmpeg encode one variant of `source_path`
  before killing it: #{@encode_time_factor} times the source's length, at
  least #{div(@variant_timeout_floor, 60_000)} minutes and at most
  #{div(@variant_timeout_ceiling, 60_000)}. A source whose length ffmpeg
  cannot read gets the floor. Override per call with the `:timeout` option.
  """
  @spec variant_timeout(String.t()) :: pos_integer()
  def variant_timeout(source_path),
    do: source_path |> probe() |> Map.fetch!(:duration_ms) |> encode_timeout()

  defp encode_timeout(nil), do: @variant_timeout_floor

  defp encode_timeout(duration_ms) do
    (duration_ms * @encode_time_factor)
    |> max(@variant_timeout_floor)
    |> min(@variant_timeout_ceiling)
  end

  # ffmpeg given an input and no output describes the input, length and
  # streams included, and exits non-zero. Read from ffmpeg itself rather than
  # ffprobe, so the transcoder needs no second executable.
  defp probe(source_path) do
    case run_ffmpeg_bounded(
           ["-nostdin", "-hide_banner"] ++ @input_limits ++ ["-i", source_path],
           @probe_timeout
         ) do
      {:exit, _status, output} -> %{duration_ms: parse_duration_ms(output), hdr?: hdr?(output)}
      _timeout_or_not_found -> %{duration_ms: nil, hdr?: false}
    end
  end

  # `Duration: 00:13:02.40`
  defp parse_duration_ms(output) do
    case Regex.run(~r/Duration: (\d+):(\d{2}):(\d{2}(?:\.\d+)?)/, output) do
      [_match, hours, minutes, seconds] ->
        {seconds, _rest} = Float.parse(seconds)

        round(
          (String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60 + seconds) * 1000
        )

      nil ->
        nil
    end
  end

  # `Stream #0:0(und): Video: hevc (Main 10), yuv420p10le(tv, bt2020nc/bt2020/smpte2084), ...`
  # The first one listed is the one encoded (`-map 0:v:0`), and the last of its
  # colours is the transfer function: these two are HDR10's and HLG's.
  defp hdr?(output) do
    case Regex.run(~r/^\s*Stream #0:\d.*?: Video: .*$/m, output) do
      [stream] -> stream =~ ~r{/(?:smpte2084|arib-std-b67)[,)]}
      nil -> false
    end
  end

  @spec derive_variant_paths(String.t()) :: [String.t()]
  def derive_variant_paths(original_path) do
    base = Path.rootname(original_path)
    Enum.map(@variant_definitions, fn %{suffix: suffix} -> base <> suffix end)
  end

  @impl Tymeslot.Media.TranscoderBehaviour
  def available? do
    find_ffmpeg() != nil
  end

  @impl Tymeslot.Media.TranscoderBehaviour
  def transcode(source_path, output_path, opts) do
    if File.exists?(source_path) do
      run_ffmpeg(source_path, output_path, opts)
    else
      {:error, :source_missing}
    end
  end

  defp run_ffmpeg(source_path, output_path, opts) do
    source = probe(source_path)
    timeout = Keyword.get_lazy(opts, :timeout, fn -> encode_timeout(source.duration_ms) end)

    case encode(source_path, output_path, source, opts, timeout) do
      {:exit, 0, _output} ->
        :ok

      {:exit, exit_code, output} ->
        transcode_failure(source_path, output_path, output, exit_code)

      :timeout ->
        Logger.error("ffmpeg transcode timed out and was killed",
          timeout_ms: timeout,
          source: source_path,
          output_path: output_path
        )

        {:error, :timeout}

      :not_found ->
        {:error, "ffmpeg not available"}
    end
  end

  # A build of ffmpeg without the zimg library has no `zscale`, and footage that
  # says it is HDR without saying in which colours cannot be mapped. A paler
  # background is better than none, so such a video is encoded unmapped, in
  # what is left of the same time.
  defp encode(source_path, output_path, %{hdr?: true}, opts, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    args = &build_ffmpeg_args(source_path, output_path, &1, opts)

    with {:exit, status, output} when status != 0 <-
           run_ffmpeg_bounded(args.([@tone_map]), timeout) do
      Logger.warning("ffmpeg could not tone map an HDR video, encoding it as it is",
        exit_code: status,
        source: source_path,
        ffmpeg_output: ffmpeg_error_excerpt(output)
      )

      run_ffmpeg_bounded(args.([]), max(deadline - System.monotonic_time(:millisecond), 0))
    end
  end

  defp encode(source_path, output_path, _sdr, opts, timeout),
    do: source_path |> build_ffmpeg_args(output_path, [], opts) |> run_ffmpeg_bounded(timeout)

  # As `System.find_executable/1`, with the PATH read through `AppEnv`.
  defp find_ffmpeg do
    path = AppEnv.get_system_env("PATH") || ""

    case :os.find_executable(~c"ffmpeg", String.to_charlist(path)) do
      false -> nil
      executable -> List.to_string(executable)
    end
  end

  # `System.cmd/3` has no timeout, and the OS process it starts outlives a
  # caller that gives up on it. A port hands over the OS pid, so a run that
  # overstays `timeout` is killed outright rather than left encoding (or
  # stalled) with nobody waiting for it.
  defp run_ffmpeg_bounded(args, timeout) do
    case find_ffmpeg() do
      nil ->
        :not_found

      executable ->
        port =
          Port.open({:spawn_executable, executable}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            :hide,
            args: args
          ])

        # nil once ffmpeg has already exited; its exit status is then
        # waiting in the mailbox and nothing will need killing.
        os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
        deadline = System.monotonic_time(:millisecond) + timeout
        await_exit(port, os_pid, deadline, "")
    end
  end

  defp await_exit(port, os_pid, deadline, output) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        await_exit(port, os_pid, deadline, keep_tail(output <> data))

      {^port, {:exit_status, status}} ->
        {:exit, status, output}
    after
      remaining ->
        kill(port, os_pid)
        :timeout
    end
  end

  defp keep_tail(output) when byte_size(output) <= @output_tail_bytes, do: output

  defp keep_tail(output),
    do: binary_part(output, byte_size(output) - @output_tail_bytes, @output_tail_bytes)

  # Through `sh`'s builtin `kill` by absolute path: a slim runtime image need
  # not ship a `kill` binary, and every one ships `/bin/sh`. The pid is an
  # integer the port reported, never input.
  defp kill(port, os_pid) do
    if is_integer(os_pid) do
      System.cmd("/bin/sh", ["-c", "kill -KILL #{os_pid}"], stderr_to_stdout: true, env: [])
    end

    # The port reports the killed process's exit and closes itself; close it
    # here only if that never comes (no pid to kill, or a kill that failed).
    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      1_000 -> if Port.info(port), do: Port.close(port)
    end
  end

  # A background video the owner replaces mid-encode is deleted underneath the
  # running job, and ffmpeg reports that as a plain non-zero exit like any other
  # error. Re-checking the source separates "the user moved on" — which no retry
  # can fix and which nobody should be alerted about — from a genuine encode
  # failure.
  defp transcode_failure(source_path, output_path, output, exit_code) do
    cond do
      not File.exists?(source_path) ->
        Logger.info("Video source removed while transcoding, abandoning variant",
          source: source_path,
          output_path: output_path
        )

        {:error, :source_missing}

      output =~ @frame_too_large ->
        Logger.warning("Video frames are too large to transcode",
          max_pixels: @max_frame_pixels,
          source: source_path,
          output_path: output_path
        )

        {:error, :frame_too_large}

      true ->
        Logger.error("ffmpeg transcode failed",
          exit_code: exit_code,
          source: source_path,
          output_path: output_path,
          ffmpeg_output: ffmpeg_error_excerpt(output)
        )

        {:error, "ffmpeg exited with status #{exit_code}"}
    end
  end

  # ffmpeg opens with its version banner and the whole `./configure` line, so
  # the first bytes of a failed run say nothing about why it failed. The reason
  # is always the last thing written.
  defp ffmpeg_error_excerpt(output) do
    output
    |> String.trim_trailing()
    |> String.slice(-@error_excerpt_chars, @error_excerpt_chars)
  end

  # `colour_filters` run on the picture once it has its final size.
  defp build_ffmpeg_args(source, output, colour_filters, opts) do
    codec = Keyword.fetch!(opts, :codec)
    max_height = Keyword.fetch!(opts, :max_height)
    format = Keyword.fetch!(opts, :format)

    # ffmpeg copies the source's metadata into its output by default, so
    # without `-map_metadata -1` a variant would republish the location and
    # capture time the upload was stripped of.
    # It also picks a subtitle track to carry over when the source has one,
    # which is where some cameras write their position: only the picture is
    # mapped, and subtitles and data are refused as well as sound.
    # `-nostdin`: nothing is ever typed at it, and an ffmpeg that reads stdin
    # can stop to wait for input that never comes.
    base_args =
      ["-nostdin"] ++
        @input_limits ++
        ["-i", source, "-y", "-map", "0:v:0", "-an", "-sn", "-dn"] ++
        ["-map_metadata", "-1", "-map_chapters", "-1"]

    codec_args =
      case format do
        "webm" ->
          ["-c:v", codec, "-b:v", "1M", "-crf", "30"]

        "mp4" ->
          ["-c:v", codec, "-preset", "medium", "-crf", "23", "-movflags", "+faststart"]
      end

    # Shrinks the frame to fit within the box, never enlarging it, to even
    # sides, which H.264 requires.
    max_width = max_height * @max_aspect_ratio

    scale =
      "scale='min(#{max_width},iw)':'min(#{max_height},ih)'" <>
        ":force_original_aspect_ratio=decrease:force_divisible_by=2"

    picture_args = [
      "-vf",
      Enum.join([scale | colour_filters], ","),
      "-pix_fmt",
      @pixel_format
    ]

    base_args ++ codec_args ++ picture_args ++ [output]
  end
end
