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

    test "count the stop event of a submission, by the reason the booker was given", %{
      metric: metric
    } do
      assert metric.event_name == [:tymeslot, :booking, :submit, :stop]
      assert metric.tags == [:reason]
    end

    test "keep a refusal and a failure, and leave out an accepted submission", %{metric: metric} do
      assert metric.keep.(%{kind: :new, outcome: :refused, reason: :slot_taken})
      assert metric.keep.(%{kind: :new, outcome: :failed, reason: :booking_failed})
      refute metric.keep.(%{kind: :new, outcome: :confirmed, reason: :none})
      refute metric.keep.(%{kind: :series, outcome: :awaiting_approval, reason: :none})
    end
  end

  describe "the submissions counted by outcome" do
    test "are every submission, kept or not" do
      metric = metric([:tymeslot, :booking, :submit, :stop, :count])

      assert metric.event_name == [:tymeslot, :booking, :submit, :stop]
      assert metric.tags == [:kind, :outcome]
      assert is_nil(metric.keep)
    end
  end
end
