defmodule Tymeslot.Media.TranscoderBehaviour do
  @moduledoc """
  Behaviour for video transcoding operations.
  Production implementation uses ffmpeg; tests use Mox mock.
  """

  @type variant :: %{
          suffix: String.t(),
          format: String.t(),
          max_height: pos_integer(),
          codec: String.t()
        }

  @doc """
  Produces one variant of `source_path` at `output_path`.

  `{:error, :source_missing}` reports that the source file is not there — it was
  replaced or deleted after the job was queued. It is distinct from an encode
  failure because it is terminal: the bytes are gone, so no retry can succeed.
  `{:error, :timeout}` reports an encode killed for running past its limit,
  and `{:error, :frame_too_large}` a clip whose frames are over the size the
  transcoder decodes, which is terminal too.
  """
  @callback transcode(source_path :: String.t(), output_path :: String.t(), opts :: keyword()) ::
              :ok | {:error, String.t() | :source_missing | :timeout | :frame_too_large}

  @callback available?() :: boolean()
end
