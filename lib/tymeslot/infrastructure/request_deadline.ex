defmodule Tymeslot.Infrastructure.RequestDeadline do
  @moduledoc """
  One deadline over a chain of HTTP requests, for a caller that follows
  redirects by hand and must not wait on a server for longer than it can afford.

  A receive timeout alone sets no such limit: it starts afresh with every chunk
  a server sends, and with every redirect followed. Each request of the chain
  takes its timeouts from what is left of the deadline (`timeouts/2`), and none
  is sent once nothing is.

  The limit is checked between reads and does not count the time spent on name
  resolution, on the pool or on connecting, so a chain can run over it by those
  and by up to one receive timeout.
  """

  @typedoc "A point in monotonic time, in milliseconds."
  @opaque t :: integer()

  @doc "The deadline `total_ms` from now."
  @spec start(pos_integer()) :: t()
  def start(total_ms) when is_integer(total_ms) and total_ms > 0, do: now() + total_ms

  @doc """
  The timeout options for the chain's next request: the server may stay silent
  for `receive_timeout_ms`, and take what is left of the deadline to answer in
  full. `{:error, :timeout}` when nothing is left.
  """
  @spec timeouts(t(), pos_integer()) :: {:ok, keyword(pos_integer())} | {:error, :timeout}
  def timeouts(deadline, receive_timeout_ms) do
    case deadline - now() do
      left when left > 0 ->
        {:ok, [receive_timeout: min(receive_timeout_ms, left), request_timeout: left]}

      _past ->
        {:error, :timeout}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
