defmodule Tymeslot.Infrastructure.ResponseTooLargeError do
  @moduledoc """
  Returned by `Tymeslot.Infrastructure.HTTPClient` when a response body exceeds
  the request's byte budget. The transfer is aborted at the chunk that crosses
  the budget, so the oversized body is never fully held in memory.
  """

  alias Tymeslot.Infrastructure.HTTPClient

  # `message/1` reduces the URL to an origin, but a caller logging this struct
  # with `inspect/1` bypasses `message/1` entirely and would print the whole
  # URL, secrets in the path included.
  @derive {Inspect, except: [:url]}
  defexception [:url, :max_bytes]

  @impl Exception
  def message(%__MODULE__{url: url, max_bytes: max_bytes}) do
    origin = HTTPClient.log_safe_origin(url)
    "response from #{origin} exceeded the #{max_bytes} byte limit"
  end
end
