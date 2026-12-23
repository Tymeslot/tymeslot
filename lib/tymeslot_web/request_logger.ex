defmodule TymeslotWeb.RequestLogger do
  @moduledoc """
  Logs each HTTP request as one line, once its response is ready: the method,
  path, status, duration and user agent, next to the `request_id`,
  `correlation_id` and `user_id` that Logger metadata holds by then.

  It takes the place of the start and stop lines Phoenix would log, which the
  endpoint switches off on `Plug.Telemetry`. The endpoint's
  `request_log_level/1` sets the level, and keeps a path that carries a
  capability token out of these lines altogether: they have the raw path, so
  that table is all that stands between such a token and them. A plug that logs
  a path itself masks it (`Tymeslot.Infrastructure.Logging.PathMasker`), as
  `TymeslotWeb.Plugs.ForgeryProtection` does. The query string is never logged.

  A request that raises in an endpoint plug, such as one whose body
  `Plug.Parsers` refuses, emits no stop event: Phoenix renders its error from
  the connection as the endpoint received it, without the callback
  `Plug.Telemetry` registered. Its line comes from the rendered error instead,
  and has no duration.

  The method is the one the router saw, so a HEAD request reads as the GET that
  `Plug.Head` makes of it.
  """

  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.Helpers.ClientIP

  require Logger

  @handler_id "tymeslot-request-logger"
  @events [[:phoenix, :endpoint, :stop], [:phoenix, :error_rendered]]

  # The header is the client's to fill, up to several kilobytes of it.
  @max_user_agent_length 200

  @doc "Attaches the telemetry handler. Call once during startup."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach, do: :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, [])

  @doc false
  @spec handle_event([atom()], map(), map(), term()) :: :ok
  def handle_event([:phoenix, :endpoint, :stop], %{duration: duration}, %{conn: conn}, _config) do
    log(conn, conn.status, System.convert_time_unit(duration, :native, :millisecond))
  end

  def handle_event([:phoenix, :error_rendered], _render, %{conn: conn, status: status}, _config) do
    if awaited_response?(conn), do: :ok, else: log(conn, status, nil)
  end

  # `Plug.Telemetry` waits for the response in a `before_send` callback, which
  # `Plug.Conn` keeps here, so a connection with none never met that plug.
  defp awaited_response?(%Plug.Conn{private: private}), do: Map.has_key?(private, :before_send)

  defp log(conn, status, duration_ms) do
    case Endpoint.request_log_level(conn) do
      false ->
        :ok

      level ->
        Logger.log(level, message(conn, status, duration_ms),
          method: conn.method,
          path: conn.request_path,
          status: status,
          duration_ms: duration_ms,
          user_agent: conn |> ClientIP.get_user_agent() |> String.slice(0, @max_user_agent_length)
        )
    end
  end

  defp message(conn, status, nil), do: "#{conn.method} #{conn.request_path} #{status}"

  defp message(conn, status, duration_ms),
    do: "#{message(conn, status, nil)} in #{duration_ms}ms"
end
