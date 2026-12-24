defmodule TymeslotWeb.Telemetry.BookingPageMetricsTest do
  use ExUnit.Case, async: true

  @moduletag :themes
  @moduletag :unit

  alias TymeslotWeb.Telemetry.BookingPageMetrics

  defp tags_of(event_name, metadata) do
    metric = Enum.find(BookingPageMetrics.metrics(), &(&1.name == event_name))
    Map.take(metric.tag_values.(metadata), metric.tags)
  end

  describe "the published counter's theme tag" do
    test "is the catalogue key of the theme id the event carries" do
      assert tags_of([:tymeslot, :booking_page, :published, :count], %{theme: "1"}) ==
               %{theme: :quill}

      assert tags_of([:tymeslot, :booking_page, :published, :count], %{theme: "2"}) ==
               %{theme: :rhythm}
    end

    test "is other for an id no theme has, so it is not a series of its own" do
      assert tags_of([:tymeslot, :booking_page, :published, :count], %{theme: "424242"}) ==
               %{theme: :other}
    end
  end

  describe "the theme customisation counters" do
    for event <-
          ~w(option_changed background_changed color_scheme_changed palette_seed_changed rate_limited)a do
      @event event

      test "#{event} carries the theme key" do
        metadata = %{theme_id: "1"}

        assert tags_of([:tymeslot, :theme_customization, @event, :count], metadata) ==
                 %{theme: :quill}
      end
    end
  end

  describe "the slots summary" do
    setup do
      %{
        metric:
          Enum.find(
            BookingPageMetrics.metrics(),
            &(&1.name == [:tymeslot, :booking_flow, :slots_loaded, :slots])
          )
      }
    end

    test "keeps the reads that answered, some times or none", %{metric: metric} do
      assert metric.keep.(%{read: :day, result: :available})
      assert metric.keep.(%{read: :week, result: :empty})
    end

    test "leaves out the reads that failed or were refused", %{metric: metric} do
      refute metric.keep.(%{read: :day, result: :error})
      refute metric.keep.(%{read: :day, result: :rate_limited})
    end
  end
end
