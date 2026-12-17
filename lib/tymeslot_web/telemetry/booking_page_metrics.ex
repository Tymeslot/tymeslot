defmodule TymeslotWeb.Telemetry.BookingPageMetrics do
  @moduledoc """
  Booking pages: how hosts set them up and publish them, what a visitor meets
  on one, and what computing its times costs.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias Tymeslot.Themes.Telemetry, as: ThemeTelemetry
  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      page_metrics() ++
        availability_metrics() ++
        visitor_metrics() ++
        setup_metrics() ++
        theme_metrics(),
      "booking_pages"
    )
  end

  defp page_metrics do
    [
      counter("tymeslot.booking_page.published.count",
        tags: [:theme],
        tag_values: &theme_from_id(&1, :theme),
        description: "Booking pages that went live, by theme"
      ),
      counter("tymeslot.analytics.page_view.count",
        tags: [:outcome],
        description:
          "Booking page views offered to the page analytics, by whether they were recorded, " <>
            "left out (analytics off, the page's owner, a bot or a rate limit) or failed to save"
      ),
      counter("tymeslot.embed.render.count",
        tags: [:outcome, :reason],
        description:
          "Embedded booking pages by verdict: allowed, the dashboard's own preview, or rejected and why"
      )
    ]
  end

  defp availability_metrics do
    [
      summary("tymeslot.availability.compute.stop.duration",
        tags: [:entry, :source],
        unit: {:native, :millisecond},
        description:
          "Time to compute the times a booking page offers, by question (date, range, week, days, starts) and source"
      ),
      counter("tymeslot.availability.compute.stop.count",
        tags: [:entry, :result],
        description: "Availability computations by question and whether they succeeded"
      )
    ]
  end

  defp visitor_metrics do
    [
      counter("tymeslot.booking_flow.slots_loaded.count",
        tags: [:read, :result],
        description:
          "Times a visitor's page asked for a day's or a week's slots, by what came back: some, none, an error or a rate limit"
      ),
      summary("tymeslot.booking_flow.slots_loaded.slots",
        tags: [:read],
        keep: &slots_offered?/1,
        description:
          "How many times a visitor's page was offered when it asked, over the reads that came back with an answer (some times or none), not the ones that failed"
      ),
      counter("tymeslot.booking_flow.step_completed.count",
        tags: [:fact, :theme, :embedded],
        description:
          "Booking steps visitors completed, by what was collected, the theme and whether the page was embedded"
      )
    ]
  end

  defp setup_metrics do
    [
      counter("tymeslot.meeting_type.changed.count",
        tags: [:action, :shape],
        description:
          "Meeting types created, copied, seeded by onboarding, switched on or off and deleted, by kind of meeting"
      ),
      counter("tymeslot.meeting_type.limit_reached.count",
        tags: [:action],
        description: "Meeting types a host could not make because their account is at its limit"
      ),
      counter("tymeslot.availability.configured.count",
        tags: [:action],
        description:
          "Availability changes hosts made: schedules, time off, extra hours, one-day hours and breaks"
      ),
      counter("tymeslot.poll.activity.count",
        tags: [:stage],
        description: "Meeting polls by stage: drafted, created, answered and confirmed"
      )
    ]
  end

  defp theme_metrics do
    [
      counter("tymeslot.theme.selected.count",
        tags: [:theme, :surface],
        description: "Themes hosts chose for their profile or for a booking page"
      )
      | Enum.map(customisation_events(), &customisation_counter/1)
    ]
  end

  # The customisation edits `ThemeCustomizationComponent` reports. Their
  # metadata names the theme by id, which `theme_from_id/2` turns into its key
  # as the one tag; the rest of it (the value chosen, the field, a colour seed)
  # is never a tag.
  defp customisation_events do
    [
      option_changed: "A theme option other than colours and background was changed",
      background_changed: "A booking page's background was changed",
      color_scheme_changed: "A colour scheme was chosen",
      palette_seed_changed: "A custom colour was picked for the palette",
      rate_limited: "A theme edit was refused because the host edited too fast"
    ]
  end

  defp customisation_counter({event, description}) do
    counter("tymeslot.theme_customization.#{event}.count",
      tags: [:theme],
      tag_values: &theme_from_id(&1, :theme_id),
      description: description <> ", by theme"
    )
  end

  # A read that failed or was refused offered nothing because it never
  # answered, so it would pull the average down.
  defp slots_offered?(%{result: result}), do: result in [:available, :empty]

  # `key` names the metadata entry holding the theme id; the theme tag is its
  # catalogue key.
  defp theme_from_id(metadata, key),
    do: Map.put(metadata, :theme, ThemeTelemetry.tag(metadata[key]))
end
