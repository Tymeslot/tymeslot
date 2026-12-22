defmodule TymeslotWeb.EndpointRequestLogTest do
  # Not async: lowering the primary Logger level is global, and the absence
  # assertion must not see events logged by concurrently running tests.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :infrastructure
  @moduletag :integration
  @moduletag sync: :logger

  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.Factory

  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture
  alias TymeslotWeb.NotFoundError

  # The test env pins the logger at :warning, where the :info request line is
  # never emitted and an absence assertion would pass vacuously.
  defp logged(fun) do
    LogCapture.with_capture([logger_level: :info, scope: :test], fun)
    LogCapture.drain()
  end

  defp request_lines(events), do: Enum.filter(events, &Map.has_key?(&1.meta, :duration_ms))

  defp dump(events), do: Enum.map_join(events, "\n", &LogCapture.dump/1)

  test "a request logs one line, with everything needed to follow it", %{conn: conn} do
    events =
      logged(fn ->
        conn
        |> put_req_header("user-agent", "probe/1.0")
        |> put_req_header("x-request-id", "request-log-probe-id")
        |> get("/auth/login?email=visitor@example.com")
      end)

    assert [%{level: :info, msg: msg, meta: meta}] = request_lines(events)

    assert LogCapture.message_text(msg) =~ ~r"^GET /auth/login 200 in \d+ms$"

    assert %{
             method: "GET",
             path: "/auth/login",
             status: 200,
             user_agent: "probe/1.0",
             request_id: "request-log-probe-id"
           } = meta

    assert is_integer(meta.duration_ms)

    # Phoenix's own pair of lines is off, and the query string stays out.
    refute dump(events) =~ "Sent 200"
    assert length(for %{meta: %{path: "/auth/login"}} <- events, do: :line) == 1
    refute dump(events) =~ "visitor@example.com"
  end

  test "a signed-in request's line carries the user", %{conn: conn} do
    user = insert(:user)
    insert(:profile, user: user)
    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)

    events = logged(fn -> get(conn, "/dashboard/account") end)

    assert [%{meta: %{path: "/dashboard/account", user_id: user_id}}] = request_lines(events)
    assert user_id == user.id
  end

  test "a request answered before the router carries no user from the connection's last one",
       %{conn: conn} do
    # A connection's process serves one request after another.
    Logger.metadata(user_id: 4_242)

    events = logged(fn -> get(conn, "/auth/login/") end)

    assert [%{meta: %{status: 301} = meta}] = request_lines(events)
    assert meta[:user_id] == nil
  end

  test "a long user agent is cut", %{conn: conn} do
    events =
      logged(fn ->
        conn
        |> put_req_header("user-agent", String.duplicate("a", 5_000))
        |> get("/auth/login")
      end)

    assert [%{meta: %{user_agent: user_agent}}] = request_lines(events)
    assert user_agent == String.duplicate("a", 200)
  end

  test "an unknown page logs its 404 once", %{conn: conn} do
    events = logged(fn -> get(conn, "/no/such/page/anywhere") end)

    assert [%{level: :info, meta: %{status: 404}}] = request_lines(events)
  end

  test "a request whose body is refused still logs one line", %{conn: conn} do
    events =
      logged(fn ->
        assert_error_sent 400, fn ->
          conn
          |> put_req_header("content-type", "application/json")
          |> post("/auth/session", "{not json")
        end
      end)

    assert [%{level: :info, msg: msg, meta: %{status: 400, method: "POST"}}] =
             request_lines(events)

    assert LogCapture.message_text(msg) == "POST /auth/session 400"
  end

  test "a health check's line is below info", %{conn: conn} do
    assert [] = fn -> get(conn, "/healthcheck") end |> logged() |> request_lines()
  end

  # Whoever holds one of these paths may act on what it opens. The token is made
  # up, so some of the pages answer 404, which logs like any other response.
  for {page, path} <- [
        {"cancel link", "/alice/meeting/:token/cancel"},
        {"cancel link without a username", "/meeting/:token/cancel"},
        {"reschedule link", "/alice/meeting/:token/reschedule"},
        {"password reset link", "/auth/reset-password/:token"},
        {"meeting request link", "/meeting-request/:token"}
      ] do
    test "a #{page} never reaches the request log", %{conn: conn} do
      token = "request-log-probe-#{System.unique_integer([:positive])}"
      path = String.replace(unquote(path), ":token", token)

      events = logged(fn -> get_page_or_404(conn, path) end)

      assert_received {[:phoenix, :endpoint, :stop], _ref, _measurements,
                       %{conn: %{request_path: ^path}}}

      assert request_lines(events) == []
      refute dump(events) =~ token
    end
  end

  test "a token's path stays out of the log when its body is refused", %{conn: conn} do
    events =
      logged(fn ->
        assert_error_sent 400, fn ->
          conn
          |> put_req_header("content-type", "application/json")
          |> post("/auth/reset-password/request-log-probe", "{not json")
        end
      end)

    refute dump(events) =~ "request-log-probe"
  end

  defp get_page_or_404(conn, path) do
    TelemetryCapture.attach([[:phoenix, :endpoint, :stop]])
    get(conn, path)
  rescue
    NotFoundError -> :not_found
  end
end
