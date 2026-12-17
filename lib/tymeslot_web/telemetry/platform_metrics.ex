defmodule TymeslotWeb.Telemetry.PlatformMetrics do
  @moduledoc """
  Requests, LiveViews, database queries and the VM. The VM measurements come
  from `:telemetry_poller`'s default poller.
  """

  import Telemetry.Metrics

  alias Tymeslot.AppEnv
  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    phoenix_metrics() ++
      live_view_metrics() ++
      cache_metrics() ++
      Dashboard.tab(repo_metrics(), "database") ++
      vm_metrics()
  end

  defp phoenix_metrics do
    [
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond},
        description: "Time to answer a request, end to end"
      ),
      counter("phoenix.endpoint.stop.count",
        tags: [:status_class],
        tag_values: &status_class/1,
        description: "Responses by status class"
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      counter("phoenix.router_dispatch.exception.count", tags: [:route]),
      summary("phoenix.socket_connected.duration", unit: {:native, :millisecond}),
      counter("phoenix.socket_connected.count",
        tags: [:result, :transport],
        description: "Socket connection attempts, accepted or refused, by transport"
      ),
      counter("phoenix.error_rendered.count",
        tags: [:status],
        description: "Error pages rendered, by HTTP status"
      ),
      counter("tymeslot.crash_reporter.dropped.count")
    ]
  end

  defp cache_metrics do
    [
      counter("tymeslot.cache.lookup.count",
        tags: [:cache, :result],
        description:
          "Cache lookups by cache and whether they were a hit, a miss or shared another caller's work"
      )
    ]
  end

  # The view and component modules are a fixed set; the event names a client
  # sends are not, so they are left out.
  defp live_view_metrics do
    [
      summary("phoenix.live_view.mount.stop.duration",
        tags: [:view],
        tag_values: &live_view/1,
        unit: {:native, :millisecond}
      ),
      summary("phoenix.live_view.handle_params.stop.duration",
        tags: [:view],
        tag_values: &live_view/1,
        unit: {:native, :millisecond}
      ),
      summary("phoenix.live_view.handle_event.stop.duration",
        tags: [:view],
        tag_values: &live_view/1,
        unit: {:native, :millisecond}
      ),
      summary("phoenix.live_component.handle_event.stop.duration",
        tags: [:component],
        tag_values: &live_component/1,
        unit: {:native, :millisecond}
      ),
      counter("phoenix.live_view.handle_event.exception.count",
        tags: [:view],
        tag_values: &live_view/1
      ),
      counter("phoenix.live_view.mount.exception.count",
        tags: [:view],
        tag_values: &live_view/1,
        description: "LiveViews that crashed while mounting"
      ),
      counter("phoenix.live_view.handle_params.exception.count",
        tags: [:view],
        tag_values: &live_view/1,
        description: "LiveViews that crashed while handling their params"
      ),
      counter("phoenix.live_component.handle_event.exception.count",
        tags: [:component],
        tag_values: &live_component/1,
        description: "LiveComponents that crashed handling an event"
      )
    ]
  end

  # One set per repo the deployment watches for pool pressure, read from each
  # repo's own telemetry prefix, so a repo added there is measured here too.
  defp repo_metrics do
    Enum.flat_map(AppEnv.get_env(:tymeslot, :pool_pressure_repos, [Tymeslot.Repo]), fn repo ->
      prefix = Keyword.fetch!(repo.config(), :telemetry_prefix) ++ [:query]

      [
        summary(prefix ++ [:total_time],
          tags: [:source],
          unit: {:native, :millisecond},
          description: "Query time including the wait for a connection"
        ),
        summary(prefix ++ [:queue_time],
          unit: {:native, :millisecond},
          description: "Wait for a pool connection"
        ),
        summary(prefix ++ [:query_time], tags: [:source], unit: {:native, :millisecond})
      ]
    end)
  end

  defp vm_metrics do
    [
      summary("vm.memory.total", unit: {:byte, :megabyte}),
      summary("vm.memory.processes", unit: {:byte, :megabyte}),
      summary("vm.memory.binary", unit: {:byte, :megabyte}),
      summary("vm.memory.ets", unit: {:byte, :megabyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io"),
      last_value("vm.system_counts.process_count"),
      last_value("vm.system_counts.atom_count"),
      last_value("vm.system_counts.port_count")
    ]
  end

  defp status_class(%{conn: %Plug.Conn{status: status}}) when is_integer(status),
    do: %{status_class: "#{div(status, 100)}xx"}

  defp status_class(_metadata), do: %{status_class: "unknown"}

  defp live_view(%{socket: %{view: view}}), do: %{view: inspect(view)}

  defp live_component(%{component: component}), do: %{component: inspect(component)}
end
