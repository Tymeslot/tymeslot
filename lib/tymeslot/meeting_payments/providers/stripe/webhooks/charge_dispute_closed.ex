defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.ChargeDisputeClosed do
  @moduledoc """
  Stripe's `charge.dispute.closed`: a dispute was decided, or an inquiry
  ended. `Webhooks.DisputeClosed` settles the payment.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.DisputeClosed
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "charge.dispute.closed"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event),
    do: Envelope.open(event, @event_type, &Objects.dispute/1, &DisputeClosed.handle/1)
end
