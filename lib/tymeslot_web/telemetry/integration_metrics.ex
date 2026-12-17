defmodule TymeslotWeb.Telemetry.IntegrationMetrics do
  @moduledoc """
  Calendar and video providers: connecting and losing them, their syncs,
  operations and health checks, the outbound HTTP behind them and the circuit
  breakers around them. The calendar sync span measures its duration in
  native time units, like any span; the provider operations, health checks,
  connection tests, outbound requests and parser report theirs in
  milliseconds.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias TymeslotWeb.Telemetry, as: Dashboard

  @calendar_operations ~w(calendar_get_events_range calendar_create_event calendar_update_event
                          calendar_delete_event calendar_fetch_event calendar_find_moved_event)a

  @video_operations ~w(create_room create_join_url update_room delete_room)a

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      lifecycle_metrics() ++
        sync_metrics() ++
        provider_operation_metrics() ++
        health_metrics() ++
        http_metrics() ++
        lock_metrics() ++
        [
          counter("tymeslot.circuit_breaker.state_change.count",
            tags: [:kind, :provider, :old_state, :new_state],
            description:
              "Circuit breaker transitions, by what the breaker guards. Never by the breaker's name, which can hold a host"
          ),
          summary("tymeslot.parser.performance.duration",
            tags: [:parser],
            unit: :millisecond,
            description: "Time to parse iCalendar data, by parser"
          )
        ],
      "integrations"
    )
  end

  defp lifecycle_metrics do
    [
      counter("tymeslot.calendar.connected.count",
        tags: [:provider],
        description: "Calendars connected, by provider"
      ),
      counter("tymeslot.video.connected.count",
        tags: [:provider],
        description: "Video providers connected, by provider"
      ),
      counter("tymeslot.integration.disconnected.count",
        tags: [:kind, :provider],
        description: "Integrations removed by their owner or by their provider"
      ),
      counter("tymeslot.integration.reconnected.count",
        tags: [:kind, :provider],
        description: "Integrations whose credentials were proven again"
      ),
      counter("tymeslot.integration.auto_paused.count",
        tags: [:kind, :provider, :trigger],
        description: "Integrations the daily health sweep paused, and which threshold it was"
      ),
      counter("tymeslot.integration.reauth_required.count",
        tags: [:kind, :provider, :cause],
        description: "Integrations newly flagged as needing to be reconnected, and why"
      ),
      counter("tymeslot.integration.encryption_key_missing.count",
        tags: [:kind, :provider],
        description:
          "Sync attempts that met credentials under an encryption key that is missing. One integration counts again on every attempt, so this is not a count of integrations"
      ),
      counter("tymeslot.calendar.push_received.count",
        tags: [:provider, :type, :result],
        description: "Calendar provider push notifications, accepted or rejected"
      )
    ]
  end

  defp sync_metrics do
    [
      summary("tymeslot.calendar.sync.stop.duration",
        tags: [:provider, :outcome],
        unit: {:native, :millisecond},
        description: "Time one calendar sync cycle took, by how it ended"
      ),
      counter("tymeslot.calendar.sync.stop.count",
        tags: [:provider, :outcome],
        description: "Calendar sync cycles, by how they ended"
      ),
      counter("tymeslot.calendar.sync.exception.count",
        tags: [:kind],
        description:
          "Calendar sync cycles that raised, threw or exited before reaching a verdict, by the kind of failure"
      )
    ]
  end

  defp provider_operation_metrics do
    operations =
      Enum.map(@calendar_operations, &[:tymeslot, :calendar, &1]) ++
        Enum.map(@video_operations, &[:tymeslot, :video, &1])

    Enum.flat_map(operations, fn event ->
      [
        summary(event ++ [:duration],
          tags: [:provider, :status],
          unit: :millisecond,
          description: "Time a call to the provider took, by whether it succeeded"
        ),
        counter(event ++ [:count],
          tags: [:provider, :status],
          description: "Calls to the provider, by whether they succeeded"
        )
      ]
    end)
  end

  defp health_metrics do
    [
      summary("tymeslot.integration.health_check.duration",
        tags: [:type, :provider, :success],
        unit: :millisecond,
        description: "Time a scheduled health check of an integration took"
      ),
      counter("tymeslot.integration.health_check.count",
        tags: [:type, :provider, :success],
        description: "Scheduled health checks of integrations, by whether they passed"
      ),
      summary("tymeslot.integration.test_connection.duration",
        tags: [:type, :provider, :success],
        unit: :millisecond,
        description: "Time a connection test took"
      ),
      counter("tymeslot.integration.test_connection.count",
        tags: [:type, :provider, :success],
        description: "Connection tests, by integration type, provider and whether they passed"
      ),
      counter("tymeslot.video.custom_provider.meeting_created.count",
        tags: [:template_used],
        description: "Meeting links made from a custom link, with or without a template"
      )
    ]
  end

  defp http_metrics do
    [
      summary("tymeslot.http.request.duration",
        tags: [:method, :status_class],
        tag_values: &request_tags/1,
        unit: :millisecond,
        description: "Time an outbound request took, by method and status class"
      ),
      counter("tymeslot.http.request.count",
        tags: [:status_class],
        tag_values: &request_tags/1,
        description:
          "Outbound requests by status class; \"error\" is a request that got no answer"
      )
    ]
  end

  defp lock_metrics do
    [
      counter("tymeslot.lock.acquire.success.count",
        tags: [:preempted],
        description: "Integration refresh locks taken, and whether a dead holder's was taken over"
      ),
      counter("tymeslot.lock.acquire.timeout.count",
        tags: [:reason],
        description: "Integration refresh locks refused, by reason"
      )
    ]
  end

  defp request_tags(metadata) do
    %{method: Map.get(metadata, :method), status_class: status_class(metadata[:status_code])}
  end

  # `0` is what the HTTP client records for a request that got no response.
  defp status_class(code) when is_integer(code) and code >= 100, do: "#{div(code, 100)}xx"
  defp status_class(_no_response), do: "error"
end
