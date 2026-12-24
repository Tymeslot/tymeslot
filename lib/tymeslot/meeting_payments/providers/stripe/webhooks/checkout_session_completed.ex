defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted do
  @moduledoc """
  Stripe's `checkout.session.completed`: the attendee finished the checkout,
  and `Webhooks.CheckoutCompleted` completes the booking if it is paid.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.CheckoutCompleted
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "checkout.session.completed"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event),
    do: Envelope.open(event, @event_type, &Objects.checkout/1, &CheckoutCompleted.handle/1)
end
