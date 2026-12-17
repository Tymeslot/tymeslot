defmodule TymeslotWeb.Telemetry do
  @moduledoc """
  The application metrics, as `Telemetry.Metrics` definitions over the
  telemetry events Phoenix, LiveView, Ecto, Oban, Swoosh, the VM and Tymeslot
  itself emit. The admin metrics dashboard at `/admin/metrics` reports them.

  Every tag must have a small, fixed set of values: a reporter keeps one series
  per distinct tag value, in memory or as a stored label. User, meeting and
  integration ids, emails, URLs, lock keys and error strings never become tags,
  and neither does a value a client chooses, such as a LiveView event name.

  The VM measurements come from `:telemetry_poller`'s default poller, and the
  job queue depths from `Tymeslot.Jobs.QueueDepth`.
  """

  import Telemetry.Metrics

  alias Telemetry.Metrics.Counter
  alias Tymeslot.AppEnv

  @calendar_operations ~w(calendar_get_events_range calendar_create_event calendar_update_event
                          calendar_delete_event calendar_fetch_event calendar_find_moved_event)a

  @video_operations ~w(create_room create_join_url update_room delete_room)a

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Enum.map(
      phoenix_metrics() ++
        live_view_metrics() ++
        repo_metrics() ++
        job_metrics() ++
        booking_metrics() ++
        account_metrics() ++
        payment_metrics() ++
        integration_metrics() ++
        email_metrics() ++
        vm_metrics(),
      &count_every_event/1
    )
  end

  # A counter counts events whatever they measure, but the dashboard plots an
  # event only when its measurements hold the counter's key, and the Phoenix,
  # Oban and Swoosh events carry no `:count`.
  defp count_every_event(%Counter{} = metric), do: %{metric | measurement: &one/1}
  defp count_every_event(metric), do: metric

  defp one(_measurements), do: 1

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
      summary("phoenix.socket_connected.duration", unit: {:native, :millisecond})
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

  defp job_metrics do
    [
      summary("oban.job.stop.duration",
        tags: [:queue, :worker],
        tag_values: &job_tags/1,
        unit: {:native, :millisecond}
      ),
      summary("oban.job.stop.queue_time",
        tags: [:queue],
        tag_values: &job_tags/1,
        unit: {:native, :millisecond},
        description: "Wait between a job becoming available and starting"
      ),
      counter("oban.job.stop.count",
        tags: [:queue, :state],
        tag_values: &job_tags/1,
        description: "Finished jobs by outcome (success, failure, cancelled, discarded, snoozed)"
      ),
      counter("oban.job.exception.count",
        tags: [:queue, :worker],
        tag_values: &job_tags/1
      ),
      last_value("tymeslot.jobs.queue_depth.available", tags: [:queue]),
      last_value("tymeslot.jobs.queue_depth.scheduled", tags: [:queue]),
      last_value("tymeslot.jobs.queue_depth.retryable", tags: [:queue]),
      last_value("tymeslot.jobs.queue_depth.executing", tags: [:queue])
    ]
  end

  defp booking_metrics do
    [
      counter("tymeslot.booking.created.count"),
      counter("tymeslot.booking.cancelled.count"),
      counter("tymeslot.booking.rescheduled.count",
        tags: [:by],
        description: "Moves by the booker or by the host"
      ),
      counter("tymeslot.booking_page.published.count", tags: [:theme]),
      counter("tymeslot.analytics.page_view.count", tags: [:outcome])
    ]
  end

  defp account_metrics do
    [
      counter("tymeslot.auth.login_completed.count", tags: [:method]),
      counter("tymeslot.auth.email_verified.count"),
      counter("tymeslot.onboarding.completed.count")
    ]
  end

  defp payment_metrics do
    [
      counter("tymeslot.meeting_payments.booking_payment.status_changed.count",
        tags: [:to, :reason]
      ),
      summary("tymeslot.meeting_payments.webhook.received.stop.duration",
        tags: [:event_type, :processed],
        unit: {:native, :millisecond}
      ),
      summary("tymeslot.integrations.stripe.request.stop.duration",
        tags: [:operation],
        unit: {:native, :millisecond}
      ),
      counter("tymeslot.integrations.stripe.request.exception.count", tags: [:operation])
    ]
  end

  # Calendar and video operations, health checks and outbound HTTP measure
  # their own durations in milliseconds.
  defp integration_metrics do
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
        summary("tymeslot.parser.performance.duration", tags: [:parser], unit: :millisecond),
        counter("tymeslot.crash_reporter.dropped.count")
      ]
  end

  defp provider_operation(event) do
    summary(event ++ [:duration], tags: [:provider, :status], unit: :millisecond)
  end

  defp email_metrics do
    [
      summary("swoosh.deliver.stop.duration", unit: {:native, :millisecond}),
      counter("swoosh.deliver.stop.count",
        tags: [:result],
        tag_values: &delivery_result/1,
        description: "Emails handed to the mail provider, by outcome"
      ),
      counter("swoosh.deliver.exception.count")
    ]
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

  defp job_tags(%{job: job} = metadata),
    do: %{queue: job.queue, worker: job.worker, state: Map.get(metadata, :state)}

  defp delivery_result(%{error: _error}), do: %{result: :error}
  defp delivery_result(_metadata), do: %{result: :ok}
end
