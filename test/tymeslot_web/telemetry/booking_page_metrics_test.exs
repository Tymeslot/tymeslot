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

      test "#{event} carries the theme key and nothing the host typed or picked" do
        metadata = %{
          user_id: 7,
          profile_id: 8,
          theme_id: "1",
          value: "#ff00aa",
          field: "primary_colour",
          seed: "#123456"
        }

        assert tags_of([:tymeslot, :theme_customization, @event, :count], metadata) ==
                 %{theme: :quill}
      end
    end
  end
end
