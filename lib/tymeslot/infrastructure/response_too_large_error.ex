defmodule Tymeslot.Infrastructure.ResponseTooLargeError do
  @moduledoc """
  Returned by `Tymeslot.Infrastructure.HTTPClient` when a response body exceeds
  the request's byte budget. The transfer is aborted at the chunk that crosses
  the budget, so the oversized body is never fully held in memory.
  """

  # The URL can carry a secret in its path, so neither `inspect/1` nor
  # `message/1` prints it. The message also reaches users, in the video
  # connection tests.
  @derive {Inspect, except: [:url]}
  defexception [:url, :max_bytes]

  @impl Exception
  def message(%__MODULE__{max_bytes: max_bytes}),
    do: "response exceeded the #{max_bytes} byte limit"
end
