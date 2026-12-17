defmodule Tymeslot.Telegram.ChannelReport do
  @moduledoc """
  Reports a Telegram integration being connected or switched off as an
  automation `channel_changed` event, from the result of the write that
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
    case TelegramIntegrationSchema.derive_status(integration).status do
      :active -> Telemetry.channel_changed(:telegram, :connected)
      :paused -> Telemetry.channel_changed(:telegram, :disabled)
      _pending_or_auto_disabled -> :ok
    end

    result
  end

  def state(result), do: result

  @doc "A new integration is connected once it can send."
  @spec created(result()) :: result()
  def created({:ok, %TelegramIntegrationSchema{} = integration} = result) do
    if TelegramIntegrationSchema.derive_status(integration).status == :active,
      do: state(result),
      else: result
  end

  def created(result), do: result

  @doc "Unlinking the chat leaves the integration sending nothing until one is linked again."
  @spec unlinked(result()) :: result()
  def unlinked({:ok, _integration} = result) do
    Telemetry.channel_changed(:telegram, :disabled)
    result
  end

  def unlinked(result), do: result

  @doc "A chat was linked through the bot."
  @spec linked() :: :ok
  def linked, do: Telemetry.channel_changed(:telegram, :connected)

  @doc """
  The integration was switched off by the system for `reason`. Only the
  failure limit is a reason the other channels share; the rest are Telegram's
  own refusals.
  """
  @spec auto_disabled(String.t()) :: :ok
  def auto_disabled("too_many_failures"),
    do: Telemetry.channel_changed(:telegram, :disabled, :failure_limit)

  def auto_disabled(_reason), do: Telemetry.channel_changed(:telegram, :disabled, :other)
end
