defmodule Tymeslot.Infrastructure.Metrics do
  @moduledoc """
  Metrics collection for monitoring calendar operations and performance.
  Uses Telemetry for event emission.
  """

  require Logger

  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks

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
  # raised, so it is recorded as an error and logged as a failed calendar
  # operation.
  defp result_status({:error, reason}), do: %{status: :error, error: LogFormat.reason(reason)}
  defp result_status(_result), do: %{status: :success}

  @doc """
  Tracks HTTP request metrics.

  The event's `url` carries the host's `HostLabel`, not the host. For a request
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
        url: sanitize_url(url),
        status_code: status_code
      }
    )
  end

  @doc """
  Tracks circuit breaker state changes.

  `detail` is merged into the event metadata; a transition to `:open`
  carries the breaker's `:failure_count` and `:last_error` there, and every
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
           optional(:incident_started_at) => DateTime.t() | nil
         }

  @typep parser_measurements :: %{
           optional(:duration) => number(),
           optional(:size) => integer(),
           optional(:event_count) => integer()
         }
  @typep parser_metadata :: %{optional(:parser) => atom()}

  # Private functions

  defp sanitize_url(url) when is_binary(url) do
    # Remove sensitive information from URLs. Beyond stripping userinfo, the
    # path goes through the same `redact_path/1` treatment `request_target/1`
    # applies before logging, so a credential carried in the path itself
    # (Telegram's `bot<id>:<secret>`, a CalDAV/feed token) never reaches
    # telemetry metadata in the first place — logging is not the only
    # consumer of this event. The query string is dropped outright rather
    # than redacted piecemeal. The host is replaced by its label for the same
    # reason: a customer's own server can identify them.
    uri = URI.parse(url)

    URI.to_string(%{
      uri
      | userinfo: nil,
        host: HostLabel.label(uri.host),
        path: redact_path(uri.path),
        query: nil
    })
  end

  defp sanitize_url(url), do: inspect(url)

  defp calculate_events_per_second(0, _duration_ms), do: 0.0
  defp calculate_events_per_second(_event_count, 0), do: 0.0

  defp calculate_events_per_second(event_count, duration_ms) do
    Float.round(event_count * 1000 / duration_ms, 2)
  end

  # Telemetry handlers

  @spec handle_calendar_event(list(atom()), calendar_measurements(), calendar_metadata(), term()) ::
          :ok
  def handle_calendar_event(event_name, measurements, metadata, _config) do
    operation = List.last(event_name)

    Logger.info("Calendar operation completed",
      operation: operation,
      duration_ms: measurements[:duration],
      status: metadata[:status]
    )

    if metadata[:status] == :error do
      Logger.error("Calendar operation failed",
        operation: operation,
        error: metadata[:error]
      )
    end

    :ok
  end

  @spec handle_http_event(list(atom()), http_measurements(), http_metadata(), term()) :: :ok
  def handle_http_event(_event_name, measurements, metadata, _config) do
    # Only log errors or slow requests
    if metadata[:status_code] >= 400 or measurements[:duration] > 5000 do
      %{host: host, path: path} = request_target(metadata[:url])

      # Log host and path only — the query string carries calendar ids and
      # time-range parameters that are noisy and needlessly identifying. The
      # host is already a label (`sanitize_url/1`).
      Logger.warning("HTTP request issue",
        method: metadata[:method],
        host: host,
        path: path,
        status_code: metadata[:status_code],
        duration_ms: measurements[:duration]
      )
    end

    :ok
  end

  defp request_target(url) when is_binary(url) do
    uri = URI.parse(url)
    %{host: uri.host, path: redact_path(uri.path)}
  end

  defp request_target(_url), do: %{host: nil, path: nil}

  # Replace path segments that look like identifiers with `:id` so that
  # calendar ids, email addresses, and feed-subscription secrets (Google's
  # private ical addresses, Outlook GUIDs, iCloud published tokens) are never
  # written to structured logs. Rules apply in priority order:
  #   1. Any segment immediately following a `calendars` segment is an id.
  #   2. Any segment containing `@` (raw or percent-encoded as `%40`) is an
  #      email address / calendar identifier.
  #   3. Any segment starting with `private-` is a Google ical feed secret.
  #   4. Any long, mixed alphanumeric segment (>20 chars) is a token/GUID.
  #   5. Any long segment carrying a `:` separator is a credential pair —
  #      Telegram's Bot API puts `bot<id>:<secret>` in the path. `:` and `.`
  #      are inside the character class so that credentials built from them
  #      (Telegram tokens, JWT-shaped segments) cannot slip past rule 4 for
  #      want of a permitted character. Over-redacting a path segment costs
  #      log detail; under-redacting one writes a live credential to disk.
  @token_pattern ~r/^[A-Za-z0-9_.:-]{21,}$/

  defp redact_path(nil), do: nil

  defp redact_path(path) do
    segments = String.split(path, "/")

    redacted =
      Enum.reduce(segments, {[], false}, fn segment, {acc, redact_next} ->
        cond do
          redact_next -> {acc ++ [":id"], false}
          segment == "calendars" -> {acc ++ [segment], true}
          sensitive_segment?(segment) -> {acc ++ [":id"], false}
          true -> {acc ++ [segment], false}
        end
      end)

    redacted |> elem(0) |> Enum.join("/")
  end

  defp sensitive_segment?(segment) do
    String.contains?(segment, "@") or
      String.contains?(String.downcase(segment), "%40") or
      String.starts_with?(segment, "private-") or
      token_like?(segment)
  end

  defp token_like?(segment) do
    String.length(segment) > 20 and
      Regex.match?(@token_pattern, segment) and
      Regex.match?(~r/[A-Za-z]/, segment) and
      (Regex.match?(~r/[0-9]/, segment) or String.contains?(segment, ":"))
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

    if metadata[:new_state] == :open, do: alert_breaker_open(metadata)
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
