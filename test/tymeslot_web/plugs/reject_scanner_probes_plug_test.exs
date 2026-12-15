defmodule TymeslotWeb.Plugs.RejectScannerProbesPlugTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :security

  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Plugs.RejectScannerProbesPlug

  defp run(path, ip \\ {203, 0, 113, 77}) do
    :get
    |> build_conn(path)
    |> Map.put(:remote_ip, ip)
    |> put_req_header("user-agent", "probe-bot")
    |> RejectScannerProbesPlug.call([])
  end

  defp probe_events do
    Enum.filter(LogCapture.drain(), &(&1.meta[:event_type] == "scanner_probe"))
  end

  describe "rejected paths" do
    for path <- [
          "/wp-login.php",
          "/xmlrpc.php",
          "/blog/old/index.php",
          "/index.php/extra",
          "/default.asp",
          "/login.aspx",
          "/status.cgi",
          "/.env",
          "/.git/config",
          "/wp-admin",
          "/wp-includes/wlwmanifest",
          "/wp-content/plugins",
          "/phpmyadmin/",
          "/cgi-bin/luci",
          "/WP-Login.PHP",
          "/phpMyAdmin/",
          "/.ENV"
        ] do
      test "#{path} gets an empty 404" do
        conn = run(unquote(path))

        assert conn.halted
        assert conn.status == 404
        assert conn.resp_body == ""
      end
    end
  end

  describe "paths left alone" do
    for path <- [
          "/",
          "/alice",
          "/alice/intro-call",
          "/alice/wp-admin",
          "/wp-admin-tips",
          "/phpfan/meeting/abc/calendar.ics",
          "/admin",
          "/.well-known/security.txt",
          "/uploads/avatars/1/photo.png",
          "/assets/app.css",
          "/robots.txt"
        ] do
      test "#{path} passes through" do
        conn = run(unquote(path))

        refute conn.halted
        assert conn.status == nil
      end
    end
  end

  describe "the security event" do
    setup do
      LogCapture.attach(scope: :test)
    end

    test "is logged once per source, however many paths it tries" do
      for path <- ["/.env", "/wp-login.php", "/.git/config"], do: run(path, {203, 0, 113, 1})
      run("/.env", {198, 51, 100, 2})

      assert [%{level: :warning, meta: first}, %{meta: second}] = probe_events()
      assert first.ip_address == "203.0.113.0/24"
      assert first.user_agent == "probe-bot"
      assert second.ip_address == "198.51.100.0/24"
    end

    test "is not logged for an ordinary path" do
      run("/alice/intro-call")

      assert probe_events() == []
    end
  end

  describe "through the endpoint" do
    test "a probe is answered before its body is parsed", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/xmlrpc.php", "{not json")

      assert response(conn, 404) == ""
      assert %Plug.Conn.Unfetched{} = conn.body_params
    end

    test "an ordinary page still reaches the router", %{conn: conn} do
      assert conn |> get("/auth/login") |> html_response(200)
    end
  end
end
