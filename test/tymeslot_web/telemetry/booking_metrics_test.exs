defmodule TymeslotWeb.Telemetry.BookingMetricsTest do
  use ExUnit.Case, async: true

  @moduletag :bookings
  @moduletag :unit

  alias TymeslotWeb.Telemetry.BookingMetrics

  defp metric(name), do: Enum.find(BookingMetrics.metrics(), &(&1.name == name))

  describe "the submissions that were not accepted" do
    setup do
      %{metric: metric([:tymeslot, :booking, :submit_refused, :count])}
    end

    test "keep a refusal and a failure, and leave out an accepted submission", %{metric: metric} do
      assert metric.keep.(%{submission: :new, outcome: :refused, reason: :slot_taken})
      assert metric.keep.(%{submission: :new, outcome: :failed, reason: :booking_failed})
      refute metric.keep.(%{submission: :new, outcome: :confirmed, reason: :none})
      refute metric.keep.(%{submission: :series, outcome: :awaiting_approval, reason: :none})
    end
  end
end
