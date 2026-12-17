defmodule TymeslotWeb.Telemetry.SecurityMetrics do
  @moduledoc """
  Abuse signals: refused requests, bans, failed sign-ins and captcha results.
  """

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics, do: Telemetry.tab([], "security")
end
