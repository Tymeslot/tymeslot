defmodule TymeslotWeb.FallbackControllerTest do
  use TymeslotWeb.ConnCase, async: true

  import Tymeslot.Factory

  @moduletag :utils

  describe "GET / (fallback)" do
    test "returns a real 404 for unmatched paths", %{conn: conn} do
      # We need to trigger the fallback.
      # Paths like "/foo" are caught by the /:username route.
      # Paths with multiple segments like "/foo/bar" should hit the fallback.

      conn = get(conn, "/invalid/path/to/trigger/fallback")
      assert conn.status == 404
    end

    test "renders the branded 404 page with a link back to the app root", %{conn: conn} do
      body = conn |> get("/invalid/path/to/trigger/fallback") |> response(404)

      # Not the bare Phoenix "Not Found" text — a self-contained, branded page
      # whose primary action routes to "/", which sends visitors on to auth.
      # The headline is translated, so HEEx renders it as dynamic content and
      # escapes the apostrophe; the browser still shows a plain one.
      assert body =~ "This page doesn&#39;t exist"
      assert body =~ "<!DOCTYPE html>"
      assert body =~ ~s(href="/")
      assert body =~ "app.css"
    end

    test "emits no canonical link advertising the missing URL", %{conn: conn} do
      # The root layout carries a self-referential <link rel="canonical">. On a
      # 404 that would tell crawlers a dead page is its own canonical, so the
      # error response must render without it.
      conn = get(conn, "/invalid/path/to/trigger/fallback")
      refute response(conn, 404) =~ "rel=\"canonical\""
    end
  end

  describe "an unknown path asked for in another format than HTML" do
    for accept <- ["application/json", "image/png", "text/plain", "image/avif,image/webp"] do
      test "answers the branded 404 to #{accept}", %{conn: conn} do
        body =
          conn
          |> put_req_header("accept", unquote(accept))
          |> get("/invalid/path/to/trigger/fallback")
          |> response(404)

        assert body =~ "This page doesn&#39;t exist"
      end
    end

    # Paths the wildcards of the pages under a username take.
    for path <- [
          "/ads.txt",
          "/.well-known/agent.json",
          "/docs/images/setup.webp",
          "/nobody/poll/abc",
          "/nobody/series/abc",
          "/nobody/meeting/abc/cancel"
        ] do
      test "answers the branded 404 at #{path}", %{conn: conn} do
        {404, headers, body} =
          assert_error_sent(404, fn ->
            conn |> put_req_header("accept", "application/json") |> get(unquote(path))
          end)

        assert {"content-type", "text/html; charset=utf-8"} in headers
        assert body =~ "This page doesn&#39;t exist"
      end
    end
  end

  describe "a page that exists, asked for in another format than HTML" do
    test "still answers 406", %{conn: conn} do
      assert_error_sent(406, fn ->
        conn |> put_req_header("accept", "application/json") |> get("/auth/login")
      end)
    end

    test "an organiser's pages still answer 406, however the name is typed",
         %{conn: conn} do
      insert(:profile, username: "format-host")

      for path <- [
            "/format-host",
            "/Format-Host",
            "/format-host/quick-chat",
            "/format-host/poll/abc",
            "/format-host/meeting/abc/cancel"
          ] do
        assert_error_sent(406, fn ->
          conn |> put_req_header("accept", "application/json") |> get(path)
        end)
      end
    end
  end
end
