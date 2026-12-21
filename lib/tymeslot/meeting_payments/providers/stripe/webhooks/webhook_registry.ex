defmodule Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.WebhookRegistry do
  @moduledoc """
  Maps Stripe Connect event types to per-event handler modules, each
  of which translates its event and hands it to the domain's own handler in
  `Tymeslot.MeetingPayments.Webhooks`. The
  registry intentionally only knows about the small set of events the
  meeting-payments feature subscribes to; any other event from Stripe
  is unhandled (`nil`), and `Tymeslot.Payments.Webhooks.Ingress` logs it
  and acknowledges it.
  """

  @behaviour Tymeslot.Payments.Behaviours.WebhookRegistry

  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.{
    AccountDeauthorized,
    AccountUpdated,
    ChargeDisputeClosed,
    ChargeDisputeCreated,
    ChargeRefunded,
    CheckoutSessionAsyncPaymentFailed,
    CheckoutSessionCompleted,
    CheckoutSessionExpired,
    RefundUpdated
  }

  alias Tymeslot.Payments.Behaviours.WebhookRegistry

  @impl WebhookRegistry
  @spec handler_for(String.t()) :: module() | :ignore | nil
  def handler_for(event_type), do: Map.get(handlers(), event_type)

  # A function rather than a module attribute, so this module is not a
  # compile-time dependant of every handler.
  defp handlers do
    %{
      "checkout.session.completed" => CheckoutSessionCompleted,
      # An asynchronous payment method (e.g. SEPA Direct Debit) that settles
      # after Checkout completes fires this event with the session in its
      # final "paid" state. Reusing the same handler is safe: the session
      # reads as `:paid` (`Objects.checkout/1`), the one state the domain's
      # `CheckoutCompleted` confirms a booking on, and that handler is
      # idempotent on `last_event_id` like any replay.
      "checkout.session.async_payment_succeeded" => CheckoutSessionCompleted,
      "checkout.session.async_payment_failed" => CheckoutSessionAsyncPaymentFailed,
      "checkout.session.expired" => CheckoutSessionExpired,
      "charge.refunded" => ChargeRefunded,
      # A refund that changed after Stripe accepted it. Stripe's older
      # `charge.refund.updated` carries the same refund object, so an
      # endpoint subscribed to it instead is handled alike.
      "refund.updated" => RefundUpdated,
      "charge.refund.updated" => RefundUpdated,
      "charge.dispute.created" => ChargeDisputeCreated,
      "charge.dispute.closed" => ChargeDisputeClosed,
      "account.updated" => AccountUpdated,
      "account.application.deauthorized" => AccountDeauthorized
    }
  end
end
