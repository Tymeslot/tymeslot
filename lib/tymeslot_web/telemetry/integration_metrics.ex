defmodule TymeslotWeb.Telemetry.IntegrationMetrics do
  @moduledoc """
  Calendar and video providers: their operations, health checks, the outbound
  HTTP behind them and the circuit breakers around them. These events measure
  their own durations in milliseconds.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @calendar_operations ~w(calendar_get_events_range calendar_create_event calendar_update_event
                          calendar_delete_event calendar_fetch_event calendar_find_moved_event)a

  @video_operations ~w(create_room create_join_url update_room delete_room)a

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
      Enum.map(@calendar_operations, &provider_operation([:tymeslot, :calendar, &1])) ++
        Enum.map(@video_operations, &provider_operation([:tymeslot, :video, &1])) ++
        [
          summary("tymeslot.integration.health_check.duration",
            tags: [:type, :provider, :success],
            unit: :millisecond
          ),
          summary("tymeslot.http.request.duration", tags: [:method], unit: :millisecond),
          counter("tymeslot.http.request.count", tags: [:status_code]),
          counter("tymeslot.circuit_breaker.state_change.count", tags: [:new_state]),
          counter("tymeslot.lock.acquire.timeout.count"),
          summary("tymeslot.parser.performance.duration", tags: [:parser], unit: :millisecond)
        ],
      "integrations"
    )
  end

  defp provider_operation(event) do
    summary(event ++ [:duration], tags: [:provider, :status], unit: :millisecond)
  end
end
