defmodule Tymeslot.Telegram.ChannelReport do
  @moduledoc """
  Reports a Telegram integration being connected, switched off or deleted as
  an automation `channel_changed` event, from the result of the write that
  changed it. Each function hands the result back unchanged, so it ends a
  pipeline.
  """

  alias Tymeslot.Notifications.Telemetry
  alias Tymeslot.Telegram.TelegramIntegrationSchema

  @type result :: {:ok, TelegramIntegrationSchema.t()} | {:error, term()}

  @doc """
  A write that leaves the integration sending has connected it; one that
  leaves it paused has been its owner switching it off. One still waiting for
  its chat, or auto-disabled, is neither.
  """
  @spec state(result()) :: result()
  def state({:ok, %TelegramIntegrationSchema{} = integration} = result) do
    Telemetry.channel_status(
      :telegram,
      TelegramIntegrationSchema.derive_status(integration).status
    )

    result
  end

  def state(result), do: result

  @doc "A new integration is connected once it can send."
  @spec created(result()) :: result()
  def created({:ok, %TelegramIntegrationSchema{} = integration} = result) do
    if sending?(integration), do: state(result), else: result
  end

  def created(result), do: result

  @doc """
  Unlinking the chat leaves the integration sending nothing until one is
  linked again, so it counts as switched off when `previous`, the integration
  before the write, was sending. Unlinking one that had no chat, or was paused
  or auto-disabled, stops nothing.
  """
  @spec unlinked(result(), TelegramIntegrationSchema.t()) :: result()
  def unlinked({:ok, _integration} = result, %TelegramIntegrationSchema{} = previous) do
    if sending?(previous), do: Telemetry.channel_changed(:telegram, :disabled)
    result
  end

  def unlinked(result, %TelegramIntegrationSchema{}), do: result

  @doc "The integration was deleted."
  @spec removed() :: :ok
  def removed, do: Telemetry.channel_changed(:telegram, :removed)

  @doc """
  A chat was linked through the bot, which only an integration without a
  chat can take. It is connected only if it can send now that it has one; a
  link to one its owner has paused, or the system has disabled, changes
  nothing.
  """
  @spec linked(TelegramIntegrationSchema.t()) :: :ok
  def linked(%TelegramIntegrationSchema{} = updated) do
    if sending?(updated),
      do: Telemetry.channel_changed(:telegram, :connected),
      else: :ok
  end

  @doc """
  The integration was switched off by the system for `reason`, which counts
  when `previous`, the integration before the write, was sending; it is `nil`
  for one auto-disabled already.

  Only the failure limit is a reason the other channels share; a revoked token
  and an unreachable chat (kicked, or gone) are counted as Slack's equivalents,
  and a user who blocked the bot is Telegram's own.
  """
  @spec auto_disabled(TelegramIntegrationSchema.t() | nil, String.t()) :: :ok
  def auto_disabled(previous, reason) do
    if sending?(previous),
      do: Telemetry.channel_changed(:telegram, :disabled, disable_reason(reason)),
      else: :ok
  end

  defp sending?(nil), do: false

  defp sending?(integration),
    do: TelegramIntegrationSchema.derive_status(integration).status == :active

  defp disable_reason("too_many_failures"), do: :failure_limit
  defp disable_reason("invalid_token"), do: :token_revoked

  defp disable_reason(reason) when reason in ["chat_unreachable", "bot_kicked"],
    do: :channel_not_found

  defp disable_reason("bot_blocked"), do: :bot_blocked
  defp disable_reason(_reason), do: :other
end
