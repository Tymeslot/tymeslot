defmodule Tymeslot.Telegram.Installation do
  @moduledoc """
  What this installation's configuration allows of Telegram: whether the
  channel is offered at all, and whether integrations send through the
  installation's own shared bot or each through a bot of its owner's.
  """

  alias Tymeslot.AppEnv

  @spec telegram_enabled?() :: boolean()
  def telegram_enabled? do
    AppEnv.get_env(:tymeslot, :telegram_notifications_allowed, false)
  end

  @spec shared_bot_mode?() :: boolean()
  def shared_bot_mode? do
    AppEnv.get_env(:tymeslot, :telegram_shared_bot, false)
  end
end
