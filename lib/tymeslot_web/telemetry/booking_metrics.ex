defmodule TymeslotWeb.Telemetry.BookingMetrics do
  @moduledoc """
  Bookings made, moved and cancelled, whichever path made the change.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
      [
        counter("tymeslot.booking.created.count"),
        counter("tymeslot.booking.cancelled.count"),
        counter("tymeslot.booking.rescheduled.count",
          tags: [:by],
          description: "Moves by the booker or by the host"
        )
      ],
      "bookings"
    )
  end
end
