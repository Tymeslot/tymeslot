defmodule TymeslotWeb.Plugs.RejectScannerProbesPlugLoggingTest do
  # The event is logged at :info, below the level the suite runs at.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :plugs
  @moduletag :security
  @moduletag sync: :logger

  alias Tymeslot.Test.LogCapture

  setup do
    LogCapture.attach(logger_level: :info, scope: :test)
  end

  test "a scan from one source is logged once, naming the client and the pattern" do
    for path <- ["/wp-login.php", "/.env", "/.git/config"], do: probe("203.0.113.9", path)

    assert [%{level: :info, meta: meta}] = probe_events()

    assert %{ip_address: "203.0.113.0/24", user_agent: "scanner/1.0", reason: ".php"} = meta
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
