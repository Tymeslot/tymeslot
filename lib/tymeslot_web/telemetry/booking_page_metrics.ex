defmodule TymeslotWeb.Telemetry.BookingPageMetrics do
  @moduledoc """
  Booking pages: how they are set up and published, and what a visitor meets on one.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
      [
        counter("tymeslot.booking_page.published.count", tags: [:theme]),
        counter("tymeslot.analytics.page_view.count", tags: [:outcome])
      ],
      "booking_pages"
    )
  end
end
