defmodule TymeslotWeb.Plugs.CorrelationId do
  @moduledoc """
  Settles the request id and the correlation id of every HTTP request.

  Runs in the endpoint right after `Plug.RequestId`:

    * `request_id` stays what `Plug.RequestId` chose (the inbound `x-request-id`,
      or a freshly generated one), unless that value fails
      `Tymeslot.Infrastructure.CorrelationId.valid?/1`. The plug only checks an
      inbound id's length, so a value carrying any other characters is replaced
      here with a newly generated one, in the response header and the Logger
      metadata alike.
    * `correlation_id` is the inbound `x-correlation-id` when it passes
      `valid?/1`, so an upstream caller can deliberately propagate its own id;
      otherwise it is the `request_id`. Without such a caller the two are the
      same value.

  A malformed inbound `x-correlation-id` is ignored and never echoed. The
  response always carries `x-correlation-id` with the id the request settled
  on, the conn carries it as the `:correlation_id` assign, and the process
  dictionary as `CorrelationId.get_from_process/0`.
  """

  @behaviour Plug

  alias Plug.Conn
  alias Plug.RequestId
  alias Tymeslot.Infrastructure.CorrelationId
  alias Tymeslot.Infrastructure.ErrorTracking

  @correlation_id_header "x-correlation-id"
  # `Plug.RequestId`'s default response header.
  @request_id_header "x-request-id"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    # Clear any stale per-request state left behind by a previous request on
    # the same reused worker process. The ids are derived from this request's
    # headers below, never from the process dictionary.
    CorrelationId.clear_process()

    {conn, request_id} = ensure_request_id(conn)
    correlation_id = inbound_correlation_id(conn) || request_id

    # Tag this request's log lines and any exception it raises. Setting
    # `request_id` here also overwrites `Plug.RequestId`'s Logger metadata when
    # its value was replaced above.
    ErrorTracking.put_context(correlation_id: correlation_id, request_id: request_id)

    # Also put in process dictionary for non-plug code
    CorrelationId.put_in_process(correlation_id)

    conn
    |> Conn.assign(:correlation_id, correlation_id)
    |> Conn.put_resp_header(@correlation_id_header, correlation_id)
  end

  # `Plug.RequestId` runs just before this plug in the endpoint; without it (or
  # when its id fails the format) a fresh id is generated the way it would.
  defp ensure_request_id(conn) do
    case Conn.get_resp_header(conn, @request_id_header) do
      [request_id | _rest] ->
        if CorrelationId.valid?(request_id),
          do: {conn, request_id},
          else: put_new_request_id(conn)

      [] ->
        put_new_request_id(conn)
    end
  end

  defp put_new_request_id(conn) do
    request_id = RequestId.generate()
    {Conn.put_resp_header(conn, @request_id_header, request_id), request_id}
  end

  defp inbound_correlation_id(conn) do
    case Conn.get_req_header(conn, @correlation_id_header) do
      [correlation_id | _rest] -> if CorrelationId.valid?(correlation_id), do: correlation_id
      [] -> nil
    end
  end
end
