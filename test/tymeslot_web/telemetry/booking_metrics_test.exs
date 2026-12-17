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

  describe "the dashboard results" do
    for name <- [
          [:tymeslot, :dashboard, :meetings, :cancel, :confirm, :count],
          [:tymeslot, :dashboard, :meetings, :reschedule, :confirm, :count],
          [:tymeslot, :dashboard, :meetings, :calendar_move, :open, :count],
          [:tymeslot, :dashboard, :meetings, :calendar_move, :confirm, :count]
        ] do
      @name name

      test "of #{inspect(name)} read as ok or error, whatever the reason carried" do
        metric = metric(@name)

        assert metric.tag_values.(%{user_id: 1, meeting_id: 2, result: :ok}) == %{result: :ok}
        assert metric.tag_values.(%{user_id: 1, meeting_id: 2, result: ":ok"}) == %{result: :ok}

        assert metric.tag_values.(%{user_id: 1, meeting_id: 2, result: :error, reason: ":gone"}) ==
                 %{result: :error}

        assert metric.tag_values.(%{user_id: 1, meeting_id: 2, result: ":not_found"}) ==
                 %{result: :error}
      end
    end
  end
end
