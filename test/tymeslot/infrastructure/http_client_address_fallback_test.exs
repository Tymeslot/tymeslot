defmodule Tymeslot.Infrastructure.HTTPClientAddressFallbackTest do
  @moduledoc """
  A guarded request to a dual-stack server, from a machine that cannot reach
  the server's IPv4 address, taken through to real sockets.

  Nothing listens on the IPv4 loopback port, so the first connection is refused
  there, and the server answers on the IPv6 loopback alone.
  """
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Tymeslot.Infrastructure.HTTPClient

  @ipv6_loopback {0, 0, 0, 0, 0, 0, 0, 1}

  defmodule EchoPlug do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Conn.read_body(conn)
      send(Keyword.fetch!(opts, :test_pid), {:served, Conn.get_req_header(conn, "host"), body})
      Conn.send_resp(conn, 200, "over ipv6")
    end
  end

  defmodule DualStackResolver do
    @moduledoc false
    @behaviour Tymeslot.Security.DnsResolutionBehaviour

    @impl Tymeslot.Security.DnsResolutionBehaviour
    def check_private_ip(_url, _opts), do: :ok

    @impl Tymeslot.Security.DnsResolutionBehaviour
    def resolve_public(_url, _opts), do: {:ok, [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]}
  end

  setup do
    with_scoped_config(:tymeslot, :environment, :prod)
    with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
    with_scoped_config(:tymeslot, :dns_resolver_module, DualStackResolver)
    with_scoped_config(:tymeslot, :req_test_plug, nil)
    :ok
  end

  test "reaches the server over its IPv6 address, under the name the user typed" do
    {:ok, server} =
      start_supervised(
        {Bandit,
         plug: {EchoPlug, test_pid: self()},
         scheme: :http,
         ip: @ipv6_loopback,
         port: 0,
         startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    assert {:ok, %Req.Response{status: 200, body: "over ipv6"}} =
             HTTPClient.post("http://caldav.example.com:#{port}/dav", "payload", [],
               ssrf_protect: true
             )

    expected_host = "caldav.example.com:#{port}"
    assert_received {:served, [^expected_host], "payload"}
    refute_received {:served, _host, _body}
  end
end
