defmodule TymeslotWeb.Plugs.CaptureReferrerPlugTest do
  @moduledoc false

  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :analytics

  alias Plug.Test, as: PlugTest
  alias Tymeslot.Analytics.UtmExtractor
  alias Tymeslot.BookingTestHelpers
  alias TymeslotWeb.Plugs.CaptureReferrerPlug

  @session_key "scheduling_referrer"

  # Builds a GET conn (host www.example.com) with a fresh test session and an
  # optional Referer header, ready to pass through the plug.
  defp build(referer, opts \\ []) do
    method = Keyword.get(opts, :method, "GET")
    host_header = Keyword.get(opts, :host_header)

    conn =
      build_conn()
      |> Map.put(:method, method)
      |> PlugTest.init_test_session(%{})

    # Plug refuses to set the special "host" header via put_req_header/3, so
    # inject it directly into req_headers to exercise the plug's port stripping.
    conn =
      if host_header,
        do: %{conn | req_headers: [{"host", host_header} | conn.req_headers]},
        else: conn

    if referer, do: put_req_header(conn, "referer", referer), else: conn
  end

  # The session is a cookie, which is only written, and only found too large,
  # as the response is sent.
  test "a booking page opens for a visitor coming from a very long address", %{conn: conn} do
    BookingTestHelpers.seed_booking_account("1", "long-referrer-host", "Etc/UTC")
    referrer = "https://links.example.org/?next=" <> String.duplicate("a", 3_500)

    conn = conn |> put_req_header("referer", referrer) |> get("/long-referrer-host")

    assert html_response(conn, 200)
    assert get_session(conn, @session_key) == "https://links.example.org"
  end

  describe "call/2" do
    test "captures the origin of a cross-origin referrer on the initial GET" do
      conn = "https://www.google.com/search?q=tymeslot" |> build() |> CaptureReferrerPlug.call([])

      referrer = get_session(conn, @session_key)
      assert referrer == "https://www.google.com"
      assert UtmExtractor.referrer_host(referrer) == "www.google.com"
    end

    test "skips a host longer than a host name can be" do
      conn =
        "https://#{String.duplicate("a", 254)}/" |> build() |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == nil
    end

    test "uses first-touch semantics: an existing referrer is never overwritten" do
      conn =
        build_conn()
        |> PlugTest.init_test_session(%{@session_key => "https://original.example/"})
        |> put_req_header("referer", "https://later.example/")
        |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == "https://original.example/"
    end

    test "skips a same-origin referrer" do
      conn = "https://www.example.com/x" |> build() |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == nil
    end

    test "treats the referrer as same-origin even when the host header carries a port" do
      conn =
        "https://www.example.com/x"
        |> build(host_header: "www.example.com:4000")
        |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == nil
    end

    test "skips when there is no Referer header" do
      conn = nil |> build() |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == nil
    end

    test "skips an unparseable referrer" do
      conn = "not a url" |> build() |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == nil
    end

    test "does not capture on non-GET requests" do
      conn =
        "https://www.google.com/" |> build(method: "POST") |> CaptureReferrerPlug.call([])

      assert get_session(conn, @session_key) == nil
    end
  end
end
