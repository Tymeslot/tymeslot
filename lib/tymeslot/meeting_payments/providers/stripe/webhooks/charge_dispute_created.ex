defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.ChargeDisputeCreated do
  @moduledoc """
  Stripe's `charge.dispute.created`: an attendee's bank disputed a charge.
  `Webhooks.DisputeOpened` marks the payment.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.DisputeOpened
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "charge.dispute.created"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event),
    do: Envelope.open(event, @event_type, &Objects.dispute/1, &DisputeOpened.handle/1)
end
