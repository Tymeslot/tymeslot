defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired do
  @moduledoc """
  Stripe's `checkout.session.expired`: the session reached its `expires_at`
  unpaid, or was expired through the API. `Webhooks.FailAndExpire` releases
  what it held.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookHandler

  alias Tymeslot.MeetingPayments.Providers.Stripe.Objects
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.Envelope
  alias Tymeslot.MeetingPayments.Webhooks.FailAndExpire
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @event_type "checkout.session.expired"

  @impl WebhookHandler
  @spec handle(map()) :: WebhookHandler.result()
  def handle(event) do
    Envelope.open(
      event,
      @event_type,
      &Objects.checkout/1,
      &FailAndExpire.handle(&1, :webhook_expired)
    )
  end
end
