defmodule TymeslotWeb.Dashboard.AnalyticsLive.SourcesTable do
  @moduledoc """
  Renders the per-source attribution table: utm_source, visits, sign-ups,
  conversion rate. The `sources` list comes from
  `Tymeslot.Analytics.attribution_table/3`.

  A source is credited with every person it brought, so its bookings are
  labelled sign-ups: three people in one group session are three here and one
  under the summary's "Bookings", which counts sessions.

  Two layouts share one precomputed row set: a column table from the `sm`
  breakpoint up, and stacked cards below it so the four columns don't overflow
  a narrow phone screen, both under the card's title. While `loading?` is
  true a skeleton stands in for both, and with no rows one empty state
  replaces them; the title stays in every state.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Analytics
  alias TymeslotWeb.Dashboard.AnalyticsLive.Figures

  attr :sources, :list, required: true
  attr :loading?, :boolean, default: false

  @spec table(map()) :: Phoenix.LiveView.Rendered.t()
  def table(assigns) do
    rows =
      Enum.map(assigns.sources, fn row ->
        %{
          label: row.utm_source || dgettext("dashboard_analytics", "(direct / unknown)"),
          visits: row.visits,
          bookings: row.bookings,
          conversion:
            Figures.decimal(
              Analytics.conversion_rate(row.converting_visitors, row.unique_visitors)
            )
        }
      end)

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <.card padding={:none} class="overflow-hidden" data-testid="analytics-sources">
      <div class="px-6 pt-6 pb-4 text-token-xs font-black uppercase tracking-widest text-tymeslot-500">
        {dgettext("dashboard_analytics", "Traffic sources")}
      </div>
      <div :if={@loading?} class="space-y-3 p-4" aria-hidden="true">
        <div
          :for={i <- 1..3}
          class="h-6 w-full animate-pulse rounded-token-md bg-tymeslot-100"
          id={"src-skeleton-#{i}"}
        >
        </div>
      </div>

      <%!-- Table layout from the sm breakpoint up --%>
      <.empty_state
        :if={!@loading? and @rows == []}
        icon="hero-link"
        size={:sm}
        variant={:plain}
        title={dgettext("dashboard_analytics", "No traffic in this period yet")}
      />

      <table :if={!@loading? and @rows != []} class="hidden w-full text-token-sm sm:table">
        <thead class="bg-tymeslot-50">
          <tr class="text-token-xs font-black uppercase tracking-widest text-tymeslot-500">
            <th class="px-4 py-3 text-left">{dgettext("dashboard_analytics", "Source")}</th>
            <th class="px-4 py-3 text-right">{dgettext("dashboard_analytics", "Visits")}</th>
            <th class="px-4 py-3 text-right">{dgettext("dashboard_analytics", "Sign-ups")}</th>
            <th class="px-4 py-3 text-right">{dgettext("dashboard_analytics", "Conversion")}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} class="border-t border-tymeslot-100 text-tymeslot-900">
            <td class="px-4 py-3">{row.label}</td>
            <td class="px-4 py-3 text-right tabular-nums">{row.visits}</td>
            <td class="px-4 py-3 text-right tabular-nums">{row.bookings}</td>
            <td class="px-4 py-3 text-right tabular-nums">{row.conversion}%</td>
          </tr>
        </tbody>
      </table>

      <%!-- Stacked cards below the sm breakpoint --%>
      <div :if={!@loading? and @rows != []} class="divide-y divide-tymeslot-100 sm:hidden">
        <div :for={row <- @rows} class="px-4 py-3">
          <div class="font-semibold text-tymeslot-900">{row.label}</div>
          <dl class="mt-2 grid grid-cols-3 gap-2 text-token-xs">
            <div>
              <dt class="text-tymeslot-500">{dgettext("dashboard_analytics", "Visits")}</dt>
              <dd class="tabular-nums font-semibold text-tymeslot-900">{row.visits}</dd>
            </div>
            <div>
              <dt class="text-tymeslot-500">{dgettext("dashboard_analytics", "Sign-ups")}</dt>
              <dd class="tabular-nums font-semibold text-tymeslot-900">{row.bookings}</dd>
            </div>
            <div>
              <dt class="text-tymeslot-500">{dgettext("dashboard_analytics", "Conversion")}</dt>
              <dd class="tabular-nums font-semibold text-tymeslot-900">{row.conversion}%</dd>
            </div>
          </dl>
        </div>
      </div>
    </.card>
    """
  end
end
