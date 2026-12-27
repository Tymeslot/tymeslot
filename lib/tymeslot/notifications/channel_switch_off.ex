defmodule Tymeslot.Notifications.ChannelSwitchOff do
  @moduledoc """
  Switches an automation channel off on the system's behalf and queues the
  email telling its owner, both or neither: a channel that stopped sending
  without a word is found out about by a missed booking.

  The owner is told once per switch-off. Deliveries failing together each ask
  for it and only the first writes, and one switched off while its owner had
  paused it, or before it could send, stops nothing.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Notifications.Telemetry
  alias Tymeslot.Repo

  @type channel :: Ecto.Schema.t()

  @doc """
  Runs `switch_off`, a `IntegrationQueries.auto_disable/3` for the channel of
  `kind`, and queues the email when the channel was sending until then, as
  `sending?` tells from the row before the write. Returns what `switch_off`
  returned; when the email cannot be queued, the channel stays on.
  """
  @spec run(
          Telemetry.channel(),
          (-> {:ok, channel(), channel() | nil} | {:error, reason}),
          (channel() -> boolean())
        ) :: {:ok, channel(), channel() | nil} | {:error, reason | term()}
        when reason: term()
  def run(kind, switch_off, sending?) do
    transaction =
      Repo.transaction(fn ->
        with {:ok, disabled, previous} <- switch_off.(),
             :ok <- tell_owner(kind, disabled, previous && sending?.(previous)) do
          {disabled, previous}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {disabled, previous}} <- transaction, do: {:ok, disabled, previous}
  end

  defp tell_owner(kind, disabled, true),
    do: EmailScheduler.schedule_channel_switched_off(kind, disabled)

  defp tell_owner(_kind, _disabled, _was_not_sending), do: :ok
end
