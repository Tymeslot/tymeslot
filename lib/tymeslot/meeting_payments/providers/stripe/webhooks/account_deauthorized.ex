defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.AccountDeauthorized do
  @moduledoc """
  Handler for the Stripe `account.application.deauthorized` Connect event,
  sent when a host removes Tymeslot from their Stripe account.

  The event's `data.object` is the platform's *application*, so the
  connected account is read from the envelope's top-level `account`, and the
  ordering timestamp from the envelope's `created`.

  Events of the other mode never get here: the Connect ingress ignores them
  before dispatch.

  Safe to replay: once the row is retired a second delivery finds no live
  account and does nothing.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "account.application.deauthorized"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(%{"account" => account_id, "created" => created})
      when is_binary(account_id) and is_integer(created) do
    Telemetry.span_webhook(@event_type, fn ->
      retire(account_id, DateTime.from_unix!(created))
    end)
  end

  def handle(_malformed), do: Envelope.invalid(@event_type)

  defp retire(account_id, event_at) do
    case ConnectAccountRetirement.handle_deauthorized(:stripe, account_id, event_at) do
      :ok -> {:ok, :ok}
      {:error, reason} -> {{:error, :retry_later, reason}, :error}
    end
  end
end
