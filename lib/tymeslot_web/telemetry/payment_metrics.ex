defmodule TymeslotWeb.Telemetry.PaymentMetrics do
  @moduledoc """
  Payments for bookings, the Stripe webhooks that report them and the Stripe API calls behind them.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
      [
        counter("tymeslot.meeting_payments.booking_payment.status_changed.count",
          tags: [:to, :reason]
        ),
        summary("tymeslot.meeting_payments.webhook.received.stop.duration",
          tags: [:event_type, :processed],
          unit: {:native, :millisecond}
        ),
        summary("tymeslot.integrations.stripe.request.stop.duration",
          tags: [:operation],
          unit: {:native, :millisecond}
        ),
        counter("tymeslot.integrations.stripe.request.exception.count", tags: [:operation])
      ],
      "payments"
    )
  end
end
