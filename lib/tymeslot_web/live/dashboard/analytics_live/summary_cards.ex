defmodule TymeslotWeb.Dashboard.AnalyticsLive.SummaryCards do
  @moduledoc """
  Four-card summary for the analytics dashboard: total visits, unique
  visitors, total bookings, and conversion rate over the chosen window.

  Under each value a line says how it compares with the period before, where
  that period is on record (`Tymeslot.Analytics.PreviousPeriod`).

  Each card is a subgrid of three rows (label, value, comparison) shared with
  the cards beside it, so a label or a comparison that wraps to two lines never
  pushes its number out of line with its neighbours. While `loading?` is true
  each value is replaced with a skeleton, so a page load shows a brief shimmer
  rather than a misleading `0` that then jumps to the real figure.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Analytics
  alias TymeslotWeb.Dashboard.AnalyticsLive.Figures

  attr :visits, :integer, required: true
  attr :unique_visitors, :integer, required: true
  attr :bookings, :integer, required: true
  attr :converting_visitors, :integer, required: true
  attr :previous, :map, required: true, doc: "the previous period's counts, or nil before loading"
  attr :loading?, :boolean, default: false

  @spec cards(map()) :: Phoenix.LiveView.Rendered.t()
  def cards(assigns) do
    assigns =
      assign(assigns,
        conversion_rate:
          Analytics.conversion_rate(assigns.converting_visitors, assigns.unique_visitors),
        trends: trends(assigns)
      )

    ~H"""
    <div class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-4">
      <.stat_card
        label={dgettext("dashboard_analytics", "Visits")}
        value={@visits}
        trend={@trends.visits}
        loading?={@loading?}
        data-testid="visits-card"
      />
      <.stat_card
        label={dgettext("dashboard_analytics", "Unique visitors")}
        value={@unique_visitors}
        trend={@trends.unique_visitors}
        loading?={@loading?}
        data-testid="unique-visitors-card"
      />
      <.stat_card
        label={dgettext("dashboard_analytics", "Bookings")}
        value={@bookings}
        trend={@trends.bookings}
        loading?={@loading?}
        data-testid="bookings-card"
      />
      <%!-- With no visitors there is no rate to report, and "0.0%" would read
            as a measured result; a dash says "nothing to measure yet". --%>
      <.stat_card
        label={dgettext("dashboard_analytics", "Conversion (est.)")}
        value={if @unique_visitors > 0, do: "#{Figures.decimal(@conversion_rate)}%", else: "—"}
        value_label={if @unique_visitors == 0, do: dgettext("dashboard_analytics", "No visits yet")}
        trend={@trends.conversion}
        loading?={@loading?}
        data-testid="conversion-card"
      />
    </div>
    """
  end

  defp trends(%{previous: nil}),
    do: %{visits: nil, unique_visitors: nil, bookings: nil, conversion: nil}

  defp trends(%{previous: previous} = assigns) do
    current = Map.take(assigns, [:converting_visitors, :unique_visitors])

    %{
      visits: count_trend(assigns.visits, previous.visits),
      unique_visitors: count_trend(assigns.unique_visitors, previous.unique_visitors),
      bookings: count_trend(assigns.bookings, previous.bookings),
      conversion: conversion_trend(Analytics.conversion_change(current, previous))
    }
  end

  defp count_trend(_current, nil), do: nil
  defp count_trend(same, same), do: unchanged()

  defp count_trend(current, previous) when current > previous do
    dngettext(
      "dashboard_analytics",
      "%{count} more than in the previous period",
      "%{count} more than in the previous period",
      current - previous
    )
  end

  defp count_trend(current, previous) do
    dngettext(
      "dashboard_analytics",
      "%{count} fewer than in the previous period",
      "%{count} fewer than in the previous period",
      previous - current
    )
  end

  defp conversion_trend(nil), do: nil

  defp conversion_trend(change) when change > 0 do
    dgettext(
      "dashboard_analytics",
      "%{points} percentage points higher than in the previous period",
      points: Figures.decimal(change)
    )
  end

  defp conversion_trend(change) when change < 0 do
    dgettext(
      "dashboard_analytics",
      "%{points} percentage points lower than in the previous period",
      points: Figures.decimal(-change)
    )
  end

  defp conversion_trend(_no_change), do: unchanged()

  defp unchanged, do: dgettext("dashboard_analytics", "Same as in the previous period")

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :value_label, :string, default: nil, doc: "spoken in place of a placeholder value"
  attr :trend, :string, default: nil, doc: "how the value compares with the previous period"
  attr :loading?, :boolean, default: false
  attr :rest, :global

  defp stat_card(assigns) do
    ~H"""
    <.card class="row-span-3 grid grid-rows-subgrid gap-y-0" {@rest}>
      <div class="text-token-sm font-black uppercase tracking-widest text-tymeslot-500">
        {@label}
      </div>
      <div class="self-end pt-3">
        <div
          :if={@loading?}
          class="h-9 w-20 animate-pulse rounded-token-md bg-tymeslot-100"
          aria-hidden="true"
        >
        </div>
        <div
          :if={!@loading?}
          class="text-token-3xl font-black tracking-tight tabular-nums text-tymeslot-900"
        >
          <span aria-hidden={@value_label && "true"}>{@value}</span>
          <span :if={@value_label} class="sr-only">{@value_label}</span>
        </div>
      </div>
      <p
        :if={@trend && !@loading?}
        class="pt-1 text-token-xs tabular-nums text-tymeslot-500"
      >
        {@trend}
      </p>
    </.card>
    """
  end
end
