defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionAsyncPaymentFailed do
  @moduledoc """
  Stripe's `checkout.session.async_payment_failed`: an asynchronous payment
  method (SEPA Direct Debit, say) failed to settle, after
  `checkout.session.completed` arrived with `payment_status: "unpaid"`.
  `Webhooks.FailAndExpire` releases what the checkout held.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.FailAndExpire
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "checkout.session.async_payment_failed"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event) do
    Envelope.open(
      event,
      @event_type,
      &Objects.checkout/1,
      &FailAndExpire.handle(&1, :webhook_async_payment_failed)
    )
  end
end
