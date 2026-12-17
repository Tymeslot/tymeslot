defmodule TymeslotWeb.Telemetry do
  @moduledoc """
  The application metrics, as `Telemetry.Metrics` definitions over the
  telemetry events Phoenix, LiveView, Ecto, Oban, Swoosh, the VM and Tymeslot
  itself emit. The admin metrics dashboard at `/admin/metrics` reports them,
  one tab per area module below.

  Every tag must have a small, fixed set of values: a reporter keeps one series
  per distinct tag value, in memory or as a stored label. User, meeting and
  integration ids, emails, URLs, lock keys and error strings never become tags,
  and neither does a value a client chooses, such as a LiveView event name.
  """

  alias TymeslotWeb.Telemetry.AccountMetrics
  alias TymeslotWeb.Telemetry.BookingMetrics
  alias TymeslotWeb.Telemetry.BookingPageMetrics
  alias TymeslotWeb.Telemetry.IntegrationMetrics
  alias TymeslotWeb.Telemetry.JobMetrics
  alias TymeslotWeb.Telemetry.NotificationMetrics
  alias TymeslotWeb.Telemetry.PaymentMetrics
  alias TymeslotWeb.Telemetry.PlatformMetrics
  alias TymeslotWeb.Telemetry.SecurityMetrics

  @areas [
    PlatformMetrics,
    JobMetrics,
    BookingMetrics,
    BookingPageMetrics,
    AccountMetrics,
    SecurityMetrics,
    PaymentMetrics,
    IntegrationMetrics,
    NotificationMetrics
  ]

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics, do: Enum.flat_map(@areas, & &1.metrics())

  @doc """
  Files `metrics` under the dashboard tab `nav`. Without one, LiveDashboard
  groups a metric by the first segment of its name, which puts every
  `tymeslot.*` metric on a single tab.
  """
  @spec tab([Telemetry.Metrics.t()], String.t()) :: [Telemetry.Metrics.t()]
  def tab(metrics, nav) do
    Enum.map(metrics, &%{&1 | reporter_options: Keyword.put(&1.reporter_options, :nav, nav)})
  end
end
