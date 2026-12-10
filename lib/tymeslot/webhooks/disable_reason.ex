defmodule Tymeslot.Webhooks.DisableReason do
  @moduledoc """
  Encodes and decodes `WebhookSchema.disabled_reason`, which holds English
  text with the last delivery error appended when too many deliveries in a
  row have failed ("Too many consecutive failures: HTTP 503").

  The stored text stays English, so rows written at any time read the same.
  The dashboard decodes it with `kind/1` and shows a label in the reader's
  language; the match is on the prefix, since the appended error varies.
  """

  @failure_limit_prefix "Too many consecutive failures: "

  @type kind :: :failure_limit | :unknown

  @doc """
  The reason stored when the failure limit switches a webhook off,
  `last_error` being the error of the delivery that reached the limit.
  """
  @spec failure_limit(String.t()) :: String.t()
  def failure_limit(last_error), do: @failure_limit_prefix <> last_error

  @doc "Decodes a stored `disabled_reason`."
  @spec kind(String.t() | nil) :: kind()
  def kind(@failure_limit_prefix <> _last_error), do: :failure_limit
  def kind(_other), do: :unknown
end
