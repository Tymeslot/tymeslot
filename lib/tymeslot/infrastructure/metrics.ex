defmodule Tymeslot.Infrastructure.Metrics do
  @moduledoc """
  Metrics collection for monitoring calendar operations and performance.
  Uses Telemetry for event emission.
  """

  require Logger

  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.OutboundPath
  alias Tymeslot.Infrastructure.Tasks

  # A successful request slower than this is worth a log line.
  @slow_request_ms 5_000

  @doc """
  Emits a calendar operation metric.
  """
  @spec emit_calendar_operation(atom(), map(), map()) :: :ok
  def emit_calendar_operation(operation, metadata \\ %{}, measurements \\ %{}) do
    :telemetry.execute(
      [:tymeslot, :calendar, operation],
      measurements,
      metadata
    )
  end

  @doc """
  Times an operation and emits its telemetry event, `prefix ++ [operation]`,
  with the duration in milliseconds and the result's status.

  ## Options

    * `:prefix` — the event's prefix, `[:tymeslot, :calendar]` by default;
      video room operations use `[:tymeslot, :video]`.
  """
  @spec time_operation(atom(), map(), (-> term()), keyword()) :: term()
  def time_operation(operation, metadata, fun, opts \\ []) when is_function(fun, 0) do
    event = Keyword.get(opts, :prefix, [:tymeslot, :calendar]) ++ [operation]
    start_time = System.monotonic_time()

    try do
      result = fun.()
      emit_timed(event, start_time, Map.merge(metadata, result_status(result)))
      result
    rescue
      error ->
        emit_timed(
          event,
          start_time,
          Map.merge(metadata, %{status: :error, error: LogFormat.reason(error)})
        )

        reraise error, __STACKTRACE__
    end
  end

  defp emit_timed(event, start_time, metadata) do
    duration_ms =
      System.convert_time_unit(System.monotonic_time() - start_time, :native, :millisecond)

    :telemetry.execute(event, %{duration: duration_ms}, metadata)
  end

  # An operation that returns {:error, _} failed just as surely as one that
  # raised, so it is recorded as an error.
  defp result_status({:error, reason}), do: %{status: :error, error: LogFormat.reason(reason)}
  defp result_status(_result), do: %{status: :success}

  @doc """
  Tracks HTTP request metrics.

  The event's `url` is safe to log: it carries the host's `HostLabel`, not the
  host, and what `OutboundPath` keeps of the path. For a request
  pinned to an address, pass the URL under its own hostname: the label of an
  address matches no other line about the server.
  """
  @spec track_http_request(String.t(), String.t(), integer(), number()) :: :ok
  def track_http_request(method, url, status_code, duration_ms) do
    :telemetry.execute(
      [:tymeslot, :http, :request],
      %{duration: duration_ms},
      %{
        method: method,
        url: sanitize_url(method, url),
        status_code: status_code
      }
    )
  end

  @doc """
  Tracks circuit breaker state changes.

  `detail` is merged into the event metadata; a transition to `:open`
  carries the breaker's `:failure_count`, `:last_error`,
  `:incident_started_at` and `:alert_after` there, and every
  breaker its `:kind` and `:provider` labels (`:other` for a breaker started
  without them), which are what a metric groups the transitions by.
  """
  @spec track_circuit_breaker_state(any(), atom(), atom(), map()) :: :ok
  def track_circuit_breaker_state(breaker_name, old_state, new_state, detail \\ %{}) do
    :telemetry.execute(
      [:tymeslot, :circuit_breaker, :state_change],
      %{},
      %{kind: :other, provider: :other}
      |> Map.merge(detail)
      |> Map.merge(%{breaker: breaker_name, old_state: old_state, new_state: new_state})
    )
  end

  @doc """
  Tracks parsing performance.
  """
  @spec track_parsing_performance(atom(), integer(), number(), integer()) :: :ok
  def track_parsing_performance(parser_type, size, duration_ms, event_count) do
    :telemetry.execute(
      [:tymeslot, :parser, :performance],
      %{
        duration: duration_ms,
        size: size,
        event_count: event_count,
        events_per_second: calculate_events_per_second(event_count, duration_ms)
      },
      %{parser: parser_type}
    )
  end

  @doc """
  Sets up default Telemetry handlers for logging metrics.
  """
  @spec setup_handlers() :: :ok
  def setup_handlers do
    handlers = [
      {
        [:tymeslot, :calendar, :list_events],
        &__MODULE__.handle_calendar_event/4
      },
      {
        [:tymeslot, :calendar, :create_event],
        &__MODULE__.handle_calendar_event/4
      },
      {
        [:tymeslot, :calendar, :update_event],
        &__MODULE__.handle_calendar_event/4
      },
      {
        [:tymeslot, :calendar, :delete_event],
        &__MODULE__.handle_calendar_event/4
      },
      {
        [:tymeslot, :http, :request],
        &__MODULE__.handle_http_event/4
      },
      {
        [:tymeslot, :circuit_breaker, :state_change],
        &__MODULE__.handle_circuit_breaker_event/4
      },
      {
        [:tymeslot, :parser, :performance],
        &__MODULE__.handle_parser_event/4
      }
    ]

    Enum.each(handlers, fn {event, handler} ->
      :telemetry.attach(
        "#{inspect(event)}-handler",
        event,
        handler,
        nil
      )
    end)

    :ok
  end

  # Telemetry measurement and metadata types

  @typep calendar_measurements :: %{optional(:duration) => number()}
  @typep calendar_metadata :: %{optional(:status) => atom(), optional(:error) => String.t()}

  @typep http_measurements :: %{optional(:duration) => number()}
  @typep http_metadata :: %{
           optional(:status_code) => integer(),
           optional(:method) => String.t(),
           optional(:url) => String.t()
         }

  @typep circuit_breaker_measurements :: %{}
  @typep circuit_breaker_metadata :: %{
           optional(:breaker) => any(),
           optional(:old_state) => atom(),
           optional(:new_state) => atom(),
           optional(:kind) => atom(),
           optional(:provider) => atom(),
           optional(:failure_count) => non_neg_integer(),
           optional(:last_error) => String.t() | nil,
           optional(:incident_started_at) => DateTime.t() | nil,
           optional(:alert_after) => non_neg_integer() | :never
         }

  @typep parser_measurements :: %{
           optional(:duration) => number(),
           optional(:size) => integer(),
           optional(:event_count) => integer()
         }
  @typep parser_metadata :: %{optional(:parser) => atom()}

  # Private functions

  # Reduced here rather than in the handler that logs it, because logging is
  # not the only consumer of the event. Userinfo, query and fragment are
  # dropped outright rather than redacted piecemeal.
  defp sanitize_url(method, url) do
    uri = URI.parse(url)

    URI.to_string(%URI{
      scheme: uri.scheme,
      host: HostLabel.label(uri.host),
      port: uri.port,
      path: OutboundPath.loggable(method, uri)
    })
  end

  defp calculate_events_per_second(0, _duration_ms), do: 0.0
  defp calculate_events_per_second(_event_count, 0), do: 0.0

  defp calculate_events_per_second(event_count, duration_ms) do
    Float.round(event_count * 1000 / duration_ms, 2)
  end

  # Telemetry handlers

  # Always an info line: the operation that failed logs its failure itself, at
  # the level the reason deserves.
  @spec handle_calendar_event(list(atom()), calendar_measurements(), calendar_metadata(), term()) ::
          :ok
  def handle_calendar_event(event_name, measurements, metadata, _config) do
    Logger.info("Calendar operation completed",
      operation: List.last(event_name),
      duration_ms: measurements[:duration],
      status: metadata[:status],
      error: metadata[:error]
    )

    :ok
  end

  @spec handle_http_event(list(atom()), http_measurements(), http_metadata(), term()) :: :ok
  def handle_http_event(_event_name, measurements, metadata, _config) do
    case request_issue(metadata[:status_code], measurements[:duration]) do
      nil ->
        :ok

      :slow ->
        Logger.info("Slow HTTP request", request_fields(:slow, measurements, metadata))

      reason ->
        Logger.warning("HTTP request issue", request_fields(reason, measurements, metadata))
    end

    :ok
  end

  # A request that got no answer at all is tracked with status 0. A 404 or 410
  # counts as a failure like any other: not every caller logs its own.
  defp request_issue(0, _duration_ms), do: :transport_error
  defp request_issue(status, _duration_ms) when status >= 400, do: :error
  defp request_issue(_status, duration_ms) when duration_ms > @slow_request_ms, do: :slow
  defp request_issue(_status, _duration_ms), do: nil

  # Host and path are already reduced to what may be logged (`sanitize_url/2`).
  defp request_fields(reason, measurements, metadata) do
    uri = URI.parse(metadata[:url])

    [
      reason: reason,
      method: metadata[:method],
      host: uri.host,
      path: uri.path,
      status_code: metadata[:status_code],
      duration_ms: measurements[:duration]
    ]
  end

  @spec handle_circuit_breaker_event(
          list(atom()),
          circuit_breaker_measurements(),
          circuit_breaker_metadata(),
          term()
        ) :: :ok
  def handle_circuit_breaker_event(_event_name, _measurements, metadata, _config) do
    Logger.warning("Circuit breaker state changed",
      breaker: HostLabel.process_name(metadata[:breaker]),
      old_state: metadata[:old_state],
      new_state: metadata[:new_state]
    )

    if metadata[:new_state] == :open and alert_due?(metadata), do: alert_breaker_open(metadata)
    :ok
  rescue
    exception ->
      # Telemetry detaches a handler that raises, which would silence every
      # later state change until the next restart.
      Logger.error("Circuit breaker state change handler failed",
        error: LogFormat.reason(exception.__struct__)
      )

      :ok
  end

  # The breaker says how long its incident must have lasted
  # (`CircuitBreaker.start_link/1`, `:alert_after`).
  defp alert_due?(%{alert_after: :never}), do: false

  defp alert_due?(%{alert_after: alert_after, incident_started_at: %DateTime{} = started_at}),
    do: DateTime.diff(DateTime.utc_now(), started_at, :millisecond) >= alert_after

  defp alert_due?(_metadata), do: true

  # Runs in the breaker's own process, which every caller of the provider
  # asks for permission with a short timeout, so the alert (an Oban insert
  # when alert emails are on) is sent from a task rather than here. Deduplicated
  # per breaker and incident (`AlertTypes.dedup_key/2`), so a breaker
  # flapping open and half-open through a long outage alerts once every 12
  # hours at most.
  defp alert_breaker_open(metadata) do
    context = %{
      breaker: breaker_label(metadata[:breaker]),
      breaker_log_name: to_string(HostLabel.process_name(metadata[:breaker])),
      old_state: metadata[:old_state],
      failure_count: metadata[:failure_count],
      last_error: metadata[:last_error],
      incident_started_at: iso8601(metadata[:incident_started_at]),
      opened_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    Tasks.start_child(Tymeslot.TaskSupervisor, fn ->
      AdminAlerts.report(:circuit_breaker_open,
        summary: "Circuit breaker opened",
        context: context
      )
    end)
  catch
    # The task supervisor is not running (boot, shutdown): the state change
    # is still logged above.
    :exit, _reason -> :ok
  end

  defp iso8601(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso8601(nil), do: nil

  # Statically supervised breakers are named by an atom; per-host breakers
  # by their registry key, which names the provider and host. The operator
  # needs the host to know which server is down; `breaker_log_name` is the
  # name the log lines about the same breaker carry.
  defp breaker_label(name) when is_atom(name), do: Atom.to_string(name)
  defp breaker_label({:via, Registry, {_registry, key}}), do: inspect(key)
  defp breaker_label(name), do: inspect(name)

  @spec handle_parser_event(list(atom()), parser_measurements(), parser_metadata(), term()) :: :ok
  def handle_parser_event(_event_name, measurements, metadata, _config) do
    # Only log slow parsing operations (>1000ms). A large calendar is slow to
    # parse on every read, which nobody can act on, so it is no warning.
    if measurements[:duration] > 1000 do
      Logger.info("Slow parser operation",
        parser: metadata[:parser],
        duration_ms: measurements[:duration],
        size_bytes: measurements[:size],
        event_count: measurements[:event_count]
      )
    end

    :ok
  end
end
