defmodule Tymeslot.Notifications.Email.ChannelEmails do
  @moduledoc """
  The email telling an owner that the system switched one of their automation
  channels off (`Tymeslot.Notifications.ChannelSwitchOff`).

  The channel is read again at send time. One deleted or switched back on since
  sends nothing, and neither does one switched off again after that: that
  switch-off queued an email of its own.
  """

  require Logger

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.IntegrationQueries
  alias Tymeslot.Slack.DisableReason, as: SlackDisableReason
  alias Tymeslot.Slack.SlackIntegrationSchema
  alias Tymeslot.Telegram.DisableReason, as: TelegramDisableReason
  alias Tymeslot.Telegram.TelegramIntegrationSchema
  alias Tymeslot.Webhooks.DisableReason, as: WebhookDisableReason
  alias Tymeslot.Webhooks.WebhookSchema

  @behaviour Handler

  @gone "User or channel not found"
  @switched_on "Channel switched on again since"

  @channels %{
    "webhook" => {:webhook, WebhookSchema, WebhookDisableReason},
    "slack" => {:slack, SlackIntegrationSchema, SlackDisableReason},
    "telegram" => {:telegram, TelegramIntegrationSchema, TelegramDisableReason}
  }

  @impl Handler
  def expected_discard?(reason), do: reason in [@gone, @switched_on]

  @spec handle_channel_switched_off(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_channel_switched_off(%{
        "user_id" => user_id,
        "channel" => channel,
        "integration_id" => integration_id,
        "disabled_at" => disabled_at
      }) do
    {kind, schema, disable_reason} = Map.fetch!(@channels, channel)

    with {:ok, user} <- UserQueries.get_user_with_profile(user_id),
         {:ok, integration} <- IntegrationQueries.get_for_user(schema, integration_id, user_id),
         :ok <- still_switched_off(integration, disabled_at) do
      user
      |> Config.email_service_module().send_channel_switched_off(
        kind,
        integration.name,
        disable_reason.kind(integration.disabled_reason)
      )
      |> outcome(user, integration, kind)
    else
      {:error, :not_found} -> {:discard, @gone}
      {:discard, _reason} = discard -> discard
    end
  end

  defp still_switched_off(%{disabled_at: %DateTime{} = at}, disabled_at) do
    if DateTime.to_iso8601(at) == disabled_at, do: :ok, else: {:discard, @switched_on}
  end

  defp still_switched_off(_integration, _disabled_at), do: {:discard, @switched_on}

  defp outcome({:ok, _result}, user, integration, kind) do
    Logger.info("Channel switched off notice sent",
      user_id: user.id,
      channel: kind,
      integration_id: integration.id
    )

    :ok
  end

  defp outcome({:error, reason}, user, integration, kind) do
    Logger.error("Failed to send channel switched off notice",
      user_id: user.id,
      channel: kind,
      integration_id: integration.id,
      error: LogFormat.reason(reason)
    )

    DeliveryOutcome.from_error(reason, "Failed to send channel switched off notice")
  end
end
