defmodule TymeslotWeb.Plugs.RejectScannerProbesPlugLoggingTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :security

  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Plugs.RejectScannerProbesPlug

  setup do
    LogCapture.attach(scope: :test)
  end

  test "a scan from one source is logged once, naming the client, the pattern and the path" do
    for path <- ["/wp-login.php", "/.env", "/.git/config"], do: probe("203.0.113.9", path)

    assert [%{level: :warning, meta: meta}] = probe_events()

    assert %{
             ip_address: "203.0.113.0/24",
             user_agent: "scanner/1.0",
             reason: ".php /wp-login.php"
           } = meta
  end

  test "the path is logged without its query string" do
    probe("203.0.113.9", "/old/index.php?password=hunter2")

    assert [%{meta: %{reason: ".php /old/index.php"}}] = probe_events()
  end

  test "a long path is cut short" do
    probe("203.0.113.9", "/old/#{String.duplicate("a", 300)}.php")

    assert [%{meta: %{reason: reason}}] = probe_events()
    assert reason == ".php /old/" <> String.duplicate("a", 195)
  end

  test "no control character or raw byte of the path reaches the line" do
    conn = %{build_conn(:get, "/.env") | request_path: "/x\r\n\e[31m\x00y\xFF/.env"}

    RejectScannerProbesPlug.call(%{conn | path_info: [".env"]}, [])

    assert [%{meta: %{reason: ".env /x[31my/.env"}}] = probe_events()
  end

  test "each source is logged" do
    probe("203.0.113.9", "/.env")
    probe("198.51.100.7", "/.env")

    assert ["198.51.100.0/24", "203.0.113.0/24"] =
             probe_events() |> Enum.map(& &1.meta.ip_address) |> Enum.sort()
  end

  test "an ordinary request is not logged as a probe" do
    # Redirected just after the plug, so it passes through it and needs no page.
    assert "203.0.113.9" |> probe("/environment/") |> redirected_to(301) == "/environment"

    assert probe_events() == []
  end

  defp probe(ip, path) do
    build_conn()
    |> put_req_header("x-forwarded-for", ip)
    |> put_req_header("user-agent", "scanner/1.0")
    |> get(path)
  end

  defp probe_events do
    Enum.filter(LogCapture.drain(), &(&1.meta[:event_type] == "scanner_probe"))
  end
end
