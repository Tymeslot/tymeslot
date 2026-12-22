defmodule TymeslotWeb.Plugs.RejectMalformedPathPlugTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :infrastructure

  alias Tymeslot.Security.Ban
  alias TymeslotWeb.NotFoundError
  alias TymeslotWeb.Plugs.RejectMalformedPathPlug

  defp run(path), do: :get |> build_conn(path) |> RejectMalformedPathPlug.call([])

  describe "rejected paths" do
    test "a segment that decodes to invalid UTF-8" do
      conn = run("/%c0")

      assert conn.halted
      assert conn.status == 400
    end

    test "invalid UTF-8 in a later segment" do
      assert run("/alice/%ff%fe").status == 400
    end

    test "a segment that decodes to a NUL byte" do
      assert run("/alice/meeting/%00/cancel").status == 400
    end
  end

  describe "paths left alone" do
    test "the root path" do
      refute run("/").halted
    end

    test "a percent-encoded multibyte character" do
      refute run("/caf%C3%A9").halted
    end

    test "a plain username and slug" do
      refute run("/alice/intro-call").halted
    end
  end

  describe "through the endpoint" do
    test "five malformed paths ban the source, and four do not" do
      ip = "203.0.113.9"

      for _request <- 1..4, do: assert(ip |> get_from("/alice/%ff%fe") |> response(400))
      assert Ban.check(ip) == :ok

      assert ip |> get_from("/alice/%00") |> response(400)
      assert {:banned, _wait} = Ban.check(ip)
    end

    test "pages that do not exist are no evidence" do
      ip = "203.0.113.9"

      for page <- 1..6 do
        assert_raise NotFoundError, fn -> get_from(ip, "/no-such-host-#{page}") end
      end

      assert Ban.check(ip) == :ok
    end

    test "every username route answers 400 without reaching the database", %{conn: conn} do
      for path <- [
            "/%c0",
            "/%c0/intro-call",
            "/%c0/meeting/abc/cancel",
            "/%c0/meeting/abc/calendar.ics",
            "/%c0/poll/token",
            "/alice/meeting/%00/cancel"
          ] do
        assert conn |> get(path) |> response(400) == "Bad Request", path
      end
    end
  end

  defp get_from(ip, path),
    do: build_conn() |> put_req_header("x-forwarded-for", ip) |> get(path)
end
