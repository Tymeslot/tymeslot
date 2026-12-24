defmodule TymeslotWeb.Telemetry.PlatformMetrics do
  @moduledoc """
  Requests, LiveViews, caches, database queries and the VM. The VM
  measurements come from `:telemetry_poller`'s default poller.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias Tymeslot.AppEnv
  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      phoenix_metrics() ++
        live_view_metrics() ++ cache_metrics() ++ repo_metrics() ++ vm_metrics(),
      "platform"
    )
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
        drop: &forwarded?/1,
        unit: {:native, :millisecond},
        description: "Time the matched route took to answer, by route"
      ),
      counter("phoenix.router_dispatch.exception.count",
        tags: [:route],
        drop: &forwarded?/1,
        description: "Requests whose route raised, by route"
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond},
        description: "Time to accept or refuse a socket connection"
      ),
      counter("phoenix.socket_connected.count",
        tags: [:result, :transport],
        description: "Socket connection attempts, accepted or refused, by transport"
      ),
      counter("phoenix.error_rendered.count",
        tags: [:status],
        description: "Error pages rendered, by HTTP status"
      ),
      counter("tymeslot.crash_reporter.dropped.count",
        description:
          "Crashes the error tracker did not record because every one of its reporting tasks was busy"
      )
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
        unit: {:native, :millisecond},
        description: "Time a LiveView took to mount, by view"
      ),
      summary("phoenix.live_view.handle_params.stop.duration",
        tags: [:view],
        tag_values: &live_view/1,
        unit: {:native, :millisecond},
        description: "Time a LiveView took to handle its params, by view"
      ),
      summary("phoenix.live_view.handle_event.stop.duration",
        tags: [:view],
        tag_values: &live_view/1,
        unit: {:native, :millisecond},
        description: "Time a LiveView took to handle an event, by view"
      ),
      summary("phoenix.live_component.handle_event.stop.duration",
        tags: [:component],
        tag_values: &live_component/1,
        unit: {:native, :millisecond},
        description: "Time a LiveComponent took to handle an event, by component"
      ),
      counter("phoenix.live_view.handle_event.exception.count",
        tags: [:view],
        tag_values: &live_view/1,
        description: "LiveViews that crashed handling an event"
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
        summary(prefix ++ [:query_time],
          tags: [:source],
          unit: {:native, :millisecond},
          description: "Time the database spent on a query, without the wait for a connection"
        )
      ]
    end)
  end

  defp vm_metrics do
    [
      summary("vm.memory.total",
        unit: {:byte, :megabyte},
        description: "Memory the VM has allocated"
      ),
      summary("vm.memory.processes",
        unit: {:byte, :megabyte},
        description: "Memory held by processes"
      ),
      summary("vm.memory.binary",
        unit: {:byte, :megabyte},
        description: "Memory held by binaries"
      ),
      summary("vm.memory.ets",
        unit: {:byte, :megabyte},
        description: "Memory held by ETS tables"
      ),
      summary("vm.total_run_queue_lengths.total",
        description: "Processes waiting to run, across every scheduler"
      ),
      summary("vm.total_run_queue_lengths.cpu",
        description: "Processes waiting for a CPU scheduler"
      ),
      summary("vm.total_run_queue_lengths.io",
        description: "Processes waiting for a dirty IO scheduler"
      ),
      last_value("vm.system_counts.process_count", description: "Processes running"),
      last_value("vm.system_counts.atom_count", description: "Atoms in the atom table"),
      last_value("vm.system_counts.port_count", description: "Open ports and sockets")
    ]
  end

  # A router that forwards to another emits a dispatch event for the forward as
  # well as the one the inner router emits for the route it matched, so only the
  # matched route's event is measured. Phoenix marks a forward's with `:forward`.
  defp forwarded?(metadata), do: is_map_key(metadata, :forward)

  defp status_class(%{conn: %Plug.Conn{status: status}}) when is_integer(status),
    do: %{status_class: "#{div(status, 100)}xx"}

  defp status_class(_metadata), do: %{status_class: "unknown"}

  defp live_view(%{socket: %{view: view}}), do: %{view: inspect(view)}

  defp live_component(%{component: component}), do: %{component: inspect(component)}
end
