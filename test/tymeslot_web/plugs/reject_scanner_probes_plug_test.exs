defmodule TymeslotWeb.Plugs.RejectScannerProbesPlugTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :security

  alias Tymeslot.Profiles.ReservedPaths
  alias Tymeslot.Security.FieldValidators.UsernameValidator
  alias Tymeslot.Test.TelemetryCapture
  alias TymeslotWeb.Plugs.RejectScannerProbesPlug
  alias TymeslotWeb.Router

  defp run(path), do: :get |> build_conn(path) |> RejectScannerProbesPlug.call([])

  describe "rejected paths" do
    for path <- [
          "/wp-login.php",
          "/blog/xmlrpc.php",
          "/index.php/admin",
          "/default.asp",
          "/login.aspx",
          "/status.cgi",
          "/.env",
          "/.git/config",
          "/.env.production",
          "/api/.env",
          "/api/.env.local",
          "/app/.git/config",
          "/wp-admin/install",
          "/wp-includes/js",
          "/wp-content/plugins",
          "/phpmyadmin",
          "/cgi-bin/test"
        ] do
      test "#{path} gets an empty 404" do
        conn = run(unquote(path))

        assert conn.halted
        assert conn.status == 404
        assert conn.resp_body == ""
      end
    end

    test "matches whatever the case" do
      assert run("/WP-Login.PHP").status == 404
      assert run("/phpMyAdmin/index").status == 404
    end

    test "matches a percent-encoded spelling" do
      assert run("/%2Eenv").status == 404
      assert run("/wp-login%2Ephp").status == 404
    end
  end

  describe "paths left alone" do
    for path <- [
          "/",
          "/.well-known/security.txt",
          "/uploads/avatars/1/photo.png",
          "/assets/app.css",
          "/robots.txt",
          "/alice/intro-call",
          "/alice/wp-admin",
          "/wp-admin-team",
          "/php",
          "/environment",
          "/.environment",
          "/.github",
          "/%c0"
        ] do
      test "#{path} passes through" do
        conn = run(unquote(path))

        refute conn.halted
        assert conn.status == nil
      end
    end

    test "no route of the app matches" do
      paths = for %{path: path} <- Router.__routes__(), do: path

      assert "/:username" in paths
      assert Enum.filter(paths, &run(&1).halted) == []
    end

    test "every listed name a host could pick as a username is reserved" do
      pickable =
        Enum.filter(
          RejectScannerProbesPlug.first_segments(),
          &(UsernameValidator.validate(&1) == :ok)
        )

      assert "wp-admin" in pickable
      assert Enum.reject(pickable, &ReservedPaths.system_reserved?/1) == []
    end
  end

  describe "through the endpoint" do
    test "a probe is answered before its body is parsed", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/xmlrpc.php", "{not json")

      assert response(conn, 404) == ""
    end

    test "a trailing slash is not redirected first", %{conn: conn} do
      assert conn |> get("/wp-admin/") |> response(404) == ""
    end

    test "a probe writes no request log, which telemetry drives", %{conn: conn} do
      ref = TelemetryCapture.attach([[:phoenix, :endpoint, :start]])

      get(conn, "/.env")
      refute_received {[:phoenix, :endpoint, :start], ^ref, _measurements, _metadata}

      get(conn, "/robots-not-a-probe/")
      assert_received {[:phoenix, :endpoint, :start], ^ref, _measurements, _metadata}
    end
  end
end
