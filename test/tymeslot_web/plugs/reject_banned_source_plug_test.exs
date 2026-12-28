defmodule TymeslotWeb.Plugs.RejectBannedSourcePlugTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :security

  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AddressForm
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

  describe "the refusal" do
    test "is a page naming the wait in minutes, which nothing may cache" do
      Ban.ban(@ip, :timer.minutes(10), "test scanner reason")

      conn = request(@ip, "/some-host/intro-call")
      body = html_response(conn, 429)

      assert get_resp_header(conn, "retry-after") == ["600"]
      assert get_resp_header(conn, "content-type") == ["text/html; charset=utf-8"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert body =~ ~s(<html lang="en">)
      assert body =~ "Access from your network is paused"
      assert body =~ "in about 10 minutes."
      refute body =~ "test scanner reason"
    end

    test "rounds a part of a minute up" do
      Ban.ban(@ip, :timer.seconds(20), "test")

      assert html_response(request(@ip, "/"), 429) =~ "in about 1 minute."
    end

    test "speaks the browser's first language Tymeslot offers on booking pages" do
      Ban.ban(@ip, :timer.minutes(10), "test")

      for {header, lang, heading} <- [
            {"xx, de-AT;q=0.9, en;q=0.5", "de", "Der Zugriff aus Ihrem Netzwerk ist pausiert"},
            {"nl", "nl", "De toegang vanaf je netwerk is gepauzeerd"},
            {"pt-PT", "pt-PT", "O acesso a partir da sua rede está em pausa"}
          ] do
        body = html_response(request(@ip, "/", [{"accept-language", header}]), 429)

        assert body =~ ~s(<html lang="#{lang}">)
        assert body =~ heading
      end
    end

    test "is in the instance's form of address, and leaves the process's own alone" do
      Ban.ban(@ip, :timer.minutes(10), "test")
      with_scoped_config(:tymeslot, :booking_address_form, "informal")

      @ip
      |> request("/", [{"accept-language", "de"}])
      |> html_response(429)
      |> assert_addressed("Der Zugriff aus deinem Netzwerk ist pausiert", "Ihrem Netzwerk")

      assert AddressForm.current() == nil
    end

    test "falls back to the booking pages' default language when the header is unusable" do
      with_scoped_config(:tymeslot, :booking_default_locale, "fr")
      Ban.ban(@ip, :timer.minutes(10), "test")

      for header <- ["xx", String.duplicate("de,", 500), <<"de", 0xFF>>] do
        conn = request(@ip, "/", [{"accept-language", header}])
        assert html_response(conn, 429) =~ ~s(<html lang="fr">)
      end
    end

    test "is JSON for a request that asks for JSON and not for a page" do
      Ban.ban(@ip, :timer.minutes(10), "test")

      conn = request(@ip, "/", [{"accept", "application/json, text/plain, */*"}])

      assert json_response(conn, 429) == %{"errors" => %{"detail" => "Too Many Requests"}}
      assert get_resp_header(conn, "retry-after") == ["600"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      conn = request(@ip, "/", [{"accept", "text/html, application/json;q=0.5"}])
      assert html_response(conn, 429)
    end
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
          "/seat/some-token/calendar.ics",
          "/guest/some-token/calendar.ics"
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

  defp request(ip, path, headers \\ []) do
    [{"x-forwarded-for", ip} | headers]
    |> Enum.reduce(build_conn(), fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> get(path)
  end
end
