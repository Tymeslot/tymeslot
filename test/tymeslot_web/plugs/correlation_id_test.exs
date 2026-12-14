defmodule TymeslotWeb.Plugs.CorrelationIdTest do
  use ExUnit.Case, async: true

  @moduletag :plugs
  @moduletag :infrastructure

  alias Plug.Conn
  alias Plug.RequestId
  alias Plug.Test, as: PlugTest
  alias Tymeslot.Infrastructure.CorrelationId
  alias TymeslotWeb.Plugs.CorrelationId, as: CorrelationIdPlug

  describe "call/2" do
    test "with no inbound headers the correlation id is the request id" do
      conn = run_plugs(PlugTest.conn(:get, "/"))

      [request_id] = Conn.get_resp_header(conn, "x-request-id")

      assert conn.assigns[:correlation_id] == request_id
      assert Conn.get_resp_header(conn, "x-correlation-id") == [request_id]
      assert Logger.metadata()[:correlation_id] == request_id
      assert Logger.metadata()[:request_id] == request_id
      assert CorrelationId.get_from_process() == request_id

      assert %{"correlation_id" => ^request_id, "request_id" => ^request_id} =
               ErrorTracker.get_context()
    end

    test "a valid inbound x-correlation-id is honoured and echoed" do
      inbound = "upstream-trace_0042"

      conn =
        PlugTest.conn(:get, "/")
        |> Conn.put_req_header("x-correlation-id", inbound)
        |> run_plugs()

      [request_id] = Conn.get_resp_header(conn, "x-request-id")

      assert request_id != inbound
      assert conn.assigns[:correlation_id] == inbound
      assert Conn.get_resp_header(conn, "x-correlation-id") == [inbound]
      assert Logger.metadata()[:correlation_id] == inbound
      assert Logger.metadata()[:request_id] == request_id

      assert %{"correlation_id" => ^inbound, "request_id" => ^request_id} =
               ErrorTracker.get_context()
    end

    test "a valid inbound x-request-id becomes the correlation id too" do
      inbound = "upstream-request-id-0000042"

      conn =
        PlugTest.conn(:get, "/")
        |> Conn.put_req_header("x-request-id", inbound)
        |> run_plugs()

      assert Conn.get_resp_header(conn, "x-request-id") == [inbound]
      assert conn.assigns[:correlation_id] == inbound
      assert Conn.get_resp_header(conn, "x-correlation-id") == [inbound]
    end

    for {label, bad_id} <- [
          {"10 KB long", String.duplicate("a", 10_240)},
          {"containing a newline", "abcdefgh\nforged: log-line"},
          {"containing disallowed characters", "<script>alert(1)</script>"}
        ] do
      test "an inbound x-correlation-id #{label} is ignored and not echoed" do
        bad_id = unquote(bad_id)

        conn =
          PlugTest.conn(:get, "/")
          |> Conn.put_req_header("x-correlation-id", bad_id)
          |> run_plugs()

        [request_id] = Conn.get_resp_header(conn, "x-request-id")

        assert conn.assigns[:correlation_id] == request_id
        assert Conn.get_resp_header(conn, "x-correlation-id") == [request_id]
        assert Logger.metadata()[:correlation_id] == request_id
        assert %{"correlation_id" => ^request_id} = ErrorTracker.get_context()
      end
    end

    test "an inbound x-request-id that Plug.RequestId accepts but the format rejects is replaced" do
      # Plug.RequestId only checks the length (20 to 200 bytes), so a value
      # like this one reaches the response header and Logger metadata as is.
      bad_request_id = "<img src=x onerror=alert(1)>"

      conn =
        PlugTest.conn(:get, "/")
        |> Conn.put_req_header("x-request-id", bad_request_id)
        |> run_plugs()

      [request_id] = Conn.get_resp_header(conn, "x-request-id")

      assert request_id != bad_request_id
      assert CorrelationId.valid?(request_id)
      assert conn.assigns[:correlation_id] == request_id
      assert Logger.metadata()[:request_id] == request_id
      assert Logger.metadata()[:correlation_id] == request_id
    end
  end

  defp run_plugs(conn) do
    conn
    |> RequestId.call(RequestId.init([]))
    |> CorrelationIdPlug.call(CorrelationIdPlug.init([]))
  end
end
