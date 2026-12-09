defmodule Tymeslot.Analytics.TelemetryTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :analytics

  alias Tymeslot.Analytics.Telemetry
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture

  describe "emit/1" do
    test "executes the page_view event tagged with the outcome" do
      ref = TelemetryCapture.attach([Telemetry.event()])

      assert :ok = Telemetry.emit(:filtered_rate_limit)

      assert_receive {[:tymeslot, :analytics, :page_view], ^ref, %{count: 1},
                      %{outcome: :filtered_rate_limit}}
    end
  end

  describe "handle_event/4" do
    test "logs a warning for dropped or failed outcomes" do
      LogCapture.attach(scope: :test)

      for outcome <- [:filtered_rate_limit, :error] do
        Telemetry.handle_event(Telemetry.event(), %{count: 1}, %{outcome: outcome}, nil)

        assert %{level: :warning} =
                 LogCapture.await_log("Booking analytics page view dropped: #{outcome}")
      end
    end

    test "stays silent for healthy outcomes" do
      LogCapture.attach(scope: :test)

      for outcome <- [:ok, :filtered_bot, :disabled] do
        assert :ok =
                 Telemetry.handle_event(Telemetry.event(), %{count: 1}, %{outcome: outcome}, nil)
      end

      assert LogCapture.drain() == []
    end
  end
end
