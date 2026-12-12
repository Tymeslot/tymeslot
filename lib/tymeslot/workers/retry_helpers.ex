defmodule Tymeslot.Workers.RetryHelpers do
  @moduledoc """
  Shared helpers for worker retry/backoff decisions.

  A provider's `Retry-After` reaches a worker in the error message, in the
  form `Tymeslot.Integrations.Shared.RetryAfterMessage` reads. Default and
  bounds differ legitimately per provider, so each caller passes its own to
  `clamp_retry_after/2`; the clamping itself lives here.
  """

  alias Tymeslot.Integrations.Shared.RetryAfterMessage

  @doc """
  Reads the `Retry-After` seconds from the job's most recent recorded
  error, or `nil` when there is none.
  """
  @spec parse_retry_after_from_last_error(Oban.Job.t()) :: pos_integer() | nil
  def parse_retry_after_from_last_error(%Oban.Job{errors: errors}) do
    case List.last(errors) do
      %{"error" => message} -> RetryAfterMessage.parse(message)
      _no_error -> nil
    end
  end

  @doc """
  The number of seconds to wait for a provider-supplied `Retry-After` value.

  An integer is clamped to `:min` (default 0) and `:max`; anything else,
  `nil` included, yields `:default`. Both `:max` and `:default` are required,
  since each provider's quota sets its own.
  """
  @spec clamp_retry_after(term(), keyword()) :: non_neg_integer()
  def clamp_retry_after(seconds, opts) when is_integer(seconds) do
    seconds
    |> max(Keyword.get(opts, :min, 0))
    |> min(Keyword.fetch!(opts, :max))
  end

  def clamp_retry_after(_other, opts), do: Keyword.fetch!(opts, :default)
end
