defmodule Tymeslot.Slack.DisableReason do
  @moduledoc """
  Encodes and decodes `SlackIntegrationSchema.disabled_reason`.

  Two kinds of value are stored. `Tymeslot.Slack.record_failure/2` stores
  English text with the last delivery error appended when too many deliveries
  in a row have failed ("Too many consecutive failures: HTTP 503"), built by
  `failure_limit/1`. `Tymeslot.Workers.SlackWorker` stores the Slack error
  code that makes retrying pointless (`token_revoked`, `account_inactive`,
  `channel_not_found`, or `webhook_url_revoked` for a deleted Incoming
  Webhook).

  The stored values stay as they are, so rows written at any time read the
  same. The dashboard decodes them with `kind/1` and shows a label in the
  reader's language; the failure limit matches on its prefix, since the
  appended error varies.
  """

  @failure_limit_prefix "Too many consecutive failures: "

  @codes %{
    "token_revoked" => :token_revoked,
    "account_inactive" => :account_inactive,
    "channel_not_found" => :channel_not_found,
    "webhook_url_revoked" => :webhook_url_revoked
  }

  @type kind ::
          :failure_limit
          | :token_revoked
          | :account_inactive
          | :channel_not_found
          | :webhook_url_revoked
          | :unknown

  @doc """
  The reason stored when the failure limit switches an integration off,
  `last_error` being the error of the delivery that reached the limit.
  """
  @spec failure_limit(String.t()) :: String.t()
  def failure_limit(last_error), do: @failure_limit_prefix <> last_error

  @doc "Decodes a stored `disabled_reason`."
  @spec kind(String.t() | nil) :: kind()
  def kind(@failure_limit_prefix <> _last_error), do: :failure_limit
  def kind(reason) when is_binary(reason), do: Map.get(@codes, reason, :unknown)
  def kind(nil), do: :unknown
end
