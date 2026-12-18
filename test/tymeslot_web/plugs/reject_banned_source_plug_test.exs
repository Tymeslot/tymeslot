defmodule TymeslotWeb.Plugs.RejectBannedSourcePlugTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :security

  alias Tymeslot.Security.Ban
  alias Tymeslot.Test.TelemetryCapture

  @ip "203.0.113.9"

  test "a scan gets its source refused on every page" do
    for path <- ~w(/wp-login.php /.env /.git/config /phpmyadmin/ /index.asp) do
      assert request(@ip, path).status == 404
    end

    conn = request(@ip, "/")

    assert conn.status == 429
    assert get_resp_header(conn, "retry-after") == ["600"]
    assert request("198.51.100.7", "/").status != 429
  end

  test "a refused request is counted as an HTTP enforcement, and a free source's is not" do
    ref = TelemetryCapture.attach([[:tymeslot, :ban, :enforced]])
    Ban.ban(@ip, :timer.minutes(10), "test")

    assert request(@ip, "/").status == 429
    assert_received {[:tymeslot, :ban, :enforced], ^ref, %{count: 1}, %{surface: :http}}

    request("198.51.100.7", "/")
    refute_received {[:tymeslot, :ban, :enforced], ^ref, _measurements, _metadata}
  end

  test "the paths machines call still answer a banned source" do
    Ban.ban(@ip, :timer.minutes(10), "test")

    assert request(@ip, "/healthcheck").status != 429

    conn =
      build_conn()
      |> put_req_header("x-forwarded-for", @ip)
      |> post("/webhooks/google-calendar", %{})

    assert conn.status != 429
  end

  test "the calendar feeds still answer a banned source" do
    Ban.ban(@ip, :timer.minutes(10), "test")

    for path <- [
          "/free-busy/some-token",
          "/someone/meeting/some-uid/calendar.ics",
          "/seat/some-token/calendar.ics"
        ] do
      assert request(@ip, path).status != 429, path
    end
  end

  test "pages beside the calendar feeds still refuse a banned source" do
    Ban.ban(@ip, :timer.minutes(10), "test")

    for path <- [
          "/free-busy",
          "/someone/meeting/some-uid/google-calendar",
          "/someone/meeting/some-uid/calendar.ics/extra",
          "/seat/some-token"
        ] do
      assert request(@ip, path).status == 429, path
    end
  end

  defp request(ip, path) do
    build_conn()
    |> put_req_header("x-forwarded-for", ip)
    |> get(path)
  end
end
