defmodule Tymeslot.Telegram.DisableReason do
  @moduledoc """
  Decodes `TelegramIntegrationSchema.disabled_reason`, one of the codes
  `Tymeslot.Telegram` and `Tymeslot.Workers.TelegramWorker` store, into the
  kinds the automation channels share: a revoked token and an unreachable chat
  (the bot was kicked, or the chat is gone) are Slack's equivalents, and a user
  who blocked the bot is Telegram's own.
  """

  @kinds %{
    "too_many_failures" => :failure_limit,
    "invalid_token" => :token_revoked,
    "bot_blocked" => :bot_blocked,
    "bot_kicked" => :channel_not_found,
    "chat_unreachable" => :channel_not_found
  }

  @type kind :: :failure_limit | :token_revoked | :bot_blocked | :channel_not_found | :unknown

  @doc "Decodes a stored `disabled_reason`."
  @spec kind(String.t() | nil) :: kind()
  def kind(reason), do: Map.get(@kinds, reason, :unknown)
end
