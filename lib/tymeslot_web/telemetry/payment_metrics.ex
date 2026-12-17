defmodule TymeslotWeb.Telemetry.PaymentMetrics do
  @moduledoc """
  Payments for bookings, the Stripe webhooks that report them, hosts' Stripe
  Connect accounts, refunds and the Stripe API calls behind them.
  """

  import Telemetry.Metrics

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
        tags: [:to, :reason]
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
        unit: {:native, :millisecond}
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
        unit: {:native, :millisecond}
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
          "Refunds that Stripe made or refused, attempts left to retry, and refunds stuck because Stripe's refunds for the charge could not be listed"
      )
    ]
  end

  defp stripe_metrics do
    [
      summary("tymeslot.integrations.stripe.request.stop.duration",
        tags: [:operation],
        unit: {:native, :millisecond}
      ),
      counter("tymeslot.integrations.stripe.request.stop.count",
        tags: [:operation, :error_type],
        tag_values: &stripe_request_tags/1,
        description: "Stripe API calls by operation, and the Stripe error type of a failed one"
      ),
      counter("tymeslot.integrations.stripe.request.exception.count", tags: [:operation])
    ]
  end

  defp stripe_request_tags(metadata) do
    %{operation: Map.get(metadata, :operation), error_type: stripe_error_type(metadata)}
  end

  defp stripe_error_type(%{error_type: nil}), do: "none"
  defp stripe_error_type(%{error_type: type}) when type in @stripe_error_types, do: type
  defp stripe_error_type(_metadata), do: "other"
end
