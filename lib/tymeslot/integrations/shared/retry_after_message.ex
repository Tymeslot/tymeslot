defmodule Tymeslot.Integrations.Shared.RetryAfterMessage do
  @moduledoc """
  The `retry_after:<n>` marker a rate-limit error message carries when the
  provider said how many seconds to wait.

  Provider clients write it into the message of a `:rate_limited` error, and
  the jobs that wait out the limit read it back, from the error in hand or
  from one Oban recorded on an earlier attempt. Both sides go through this
  module so the format cannot drift between them.

  The module has no dependencies on purpose: the calendar providers reach it
  through `OAuthBase`, which they `use`, and anything it pulled in would join
  their compile-time dependencies.
  """

  # Tolerates `retry_after:30`, `Retry after: 30`, `retry after  30` and the
  # like, since messages already recorded in `oban_jobs` must keep parsing.
  @marker ~r/retry[_\s]after[:\s]+(\d+)/i

  @doc """
  The message carrying a wait of `seconds`.
  """
  @spec encode(non_neg_integer()) :: String.t()
  def encode(seconds) when is_integer(seconds) and seconds >= 0,
    do: "retry_after:" <> Integer.to_string(seconds)

  @doc """
  The positive number of seconds `message` asks to wait, or `nil` when it is
  not a binary, carries no marker, or encodes zero. Callers apply their own
  default and bounds.
  """
  @spec parse(term()) :: pos_integer() | nil
  def parse(message) when is_binary(message) do
    case Regex.run(@marker, message) do
      [_full, seconds] -> positive(String.to_integer(seconds))
      nil -> nil
    end
  end

  def parse(_other), do: nil

  defp positive(n) when n > 0, do: n
  defp positive(_zero), do: nil
end
