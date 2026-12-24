defmodule TymeslotWeb.Telemetry.PaymentMetrics do
  @moduledoc """
  Payments for bookings, the Stripe webhooks that report them, hosts' Stripe
  Connect accounts, refunds and the Stripe API calls behind them.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias TymeslotWeb.Telemetry, as: Dashboard

  # The `error.type` values Stripe documents, and `api_connection_error`, which
  # the Stripe client reports when no response arrived.
  @stripe_error_types ~w(
    api_connection_error api_error authentication_error card_error
    idempotency_error invalid_request_error rate_limit_error
  )

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      payment_metrics() ++
        webhook_metrics() ++ connect_metrics() ++ refund_metrics() ++ stripe_metrics(),
      "payments"
    )
  end

  defp payment_metrics do
    [
      counter("tymeslot.meeting_payments.booking_payment.status_changed.count",
        tags: [:to, :reason],
        description:
          "Booking payments that moved to a new status, by the status reached and what moved them there"
      ),
      counter("tymeslot.meeting_payments.booking_payment.succeeded.count",
        tags: [:currency, :has_video],
        description: "Bookings paid, by payment currency and whether the meeting has a video room"
      )
    ]
  end

  defp webhook_metrics do
    [
      summary("tymeslot.meeting_payments.webhook.received.stop.duration",
        tags: [:event_type, :processed],
        unit: {:native, :millisecond},
        description:
          "Time to handle a Connect webhook event, by event type and how the handler ended"
      ),
      counter("tymeslot.meeting_payments.webhook.received.stop.count",
        tags: [:event_type, :processed],
        description: "Connect webhook events handled, by event type and how the handler ended"
      ),
      counter("tymeslot.meeting_payments.webhook.received.exception.count",
        tags: [:event_type],
        description: "Connect webhook handlers that raised, by event type"
      ),
      counter("tymeslot.payments.webhook.stop.count",
        tags: [:endpoint, :result],
        description:
          "Stripe webhook deliveries by endpoint and how they were answered, " <>
            "duplicates and rejected signatures included"
      ),
      summary("tymeslot.payments.webhook.stop.duration",
        tags: [:endpoint],
        unit: {:native, :millisecond},
        description: "Time to answer a Stripe webhook delivery, by endpoint"
      ),
      counter("tymeslot.payments.webhook.exception.count",
        tags: [:endpoint],
        description: "Stripe webhook deliveries whose processing raised, by endpoint"
      )
    ]
  end

  defp connect_metrics do
    [
      counter("tymeslot.meeting_payments.connect.count",
        tags: [:stage, :reason],
        description:
          "Steps of hosts' Stripe Connect onboarding and removal, with why a step was refused"
      )
    ]
  end

  defp refund_metrics do
    [
      counter("tymeslot.meeting_payments.refund.count",
        tags: [:result],
        description:
          "Refund attempts by outcome: made, refused by Stripe, left to retry, or stuck because Stripe's refunds for the charge could not be listed. " <>
            "A refund Stripe first reports as failed and later makes counts under both failed and refunded; " <>
            "one an admin settles by hand counts as refunded"
      )
    ]
  end

  defp stripe_metrics do
    [
      summary("tymeslot.integrations.stripe.request.stop.duration",
        tags: [:operation],
        unit: {:native, :millisecond},
        description: "Time a Stripe API call took, by operation"
      ),
      counter("tymeslot.integrations.stripe.request.stop.count",
        tags: [:operation, :error_type],
        tag_values: &stripe_request_tags/1,
        description: "Stripe API calls by operation, and the Stripe error type of a failed one"
      ),
      counter("tymeslot.integrations.stripe.request.exception.count",
        tags: [:operation],
        description: "Stripe API calls that raised instead of returning, by operation"
      )
    ]
  end

  defp stripe_request_tags(metadata) do
    %{operation: Map.get(metadata, :operation), error_type: stripe_error_type(metadata)}
  end

  defp stripe_error_type(%{error_type: nil}), do: "none"
  defp stripe_error_type(%{error_type: type}) when type in @stripe_error_types, do: type
  defp stripe_error_type(_metadata), do: "other"
end
