defmodule Tymeslot.Infrastructure.HTTPClientAddressFallbackTest do
  @moduledoc """
  Requests to a dual-stack server, taken through to real sockets: over IPv4
  when the server answers there, and over IPv6 when no IPv4 connection can be
  opened.

  The loopback addresses stand in for the server's two. Where nothing listens
  on the IPv4 one, the first connection is refused.
  """
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Tymeslot.Infrastructure.HTTPClient

  @ipv4_loopback {127, 0, 0, 1}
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

      case Keyword.get(opts, :redirect_to) do
        nil -> Conn.send_resp(conn, 200, Keyword.fetch!(opts, :answer))
        url -> conn |> Conn.put_resp_header("location", url) |> Conn.send_resp(307, "")
      end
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

  test "a guarded request reaches the server over its IPv6 address, under the name the user typed" do
    port = start_server(@ipv6_loopback, answer: "over ipv6")

    assert {:ok, %Req.Response{status: 200, body: "over ipv6"}} =
             HTTPClient.post("http://caldav.example.com:#{port}/dav", "payload", [],
               ssrf_protect: true
             )

    expected_host = "caldav.example.com:#{port}"
    assert_received {:served, [^expected_host], "payload"}
    refute_received {:served, _host, _body}
  end

  describe "a request to a fixed provider's hostname" do
    test "goes over IPv4 when the server answers there" do
      port = start_server(@ipv4_loopback, answer: "over ipv4")
      start_server(@ipv6_loopback, answer: "over ipv6", port: port)

      assert {:ok, %Req.Response{body: "over ipv4"}} =
               HTTPClient.post("http://localhost:#{port}/", "payload")

      assert_received {:served, _host, "payload"}
      refute_received {:served, _host, _body}
    end

    test "goes over IPv6 when no IPv4 connection can be opened" do
      port = start_server(@ipv6_loopback, answer: "over ipv6")

      assert {:ok, %Req.Response{status: 200, body: "over ipv6"}} =
               HTTPClient.post("http://localhost:#{port}/", "payload", [],
                 connect_options: [transport_opts: [nodelay: true]]
               )

      assert_received {:served, _host, "payload"}
      refute_received {:served, _host, _body}
    end

    test "is not sent again once a redirect shows the server received it" do
      {:ok, closed} = :gen_tcp.listen(0, ip: @ipv4_loopback)
      {:ok, closed_port} = :inet.port(closed)
      :ok = :gen_tcp.close(closed)

      port =
        start_server(@ipv4_loopback, redirect_to: "http://127.0.0.1:#{closed_port}/")

      start_server(@ipv6_loopback, answer: "over ipv6", port: port)

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               HTTPClient.post("http://localhost:#{port}/", "payload")

      assert_received {:served, _host, "payload"}
      refute_received {:served, _host, _body}
    end
  end

  defp start_server(ip, opts) do
    {port, plug_opts} = Keyword.pop(opts, :port, 0)

    server =
      start_supervised!(
        {Bandit,
         plug: {EchoPlug, [test_pid: self()] ++ plug_opts},
         scheme: :http,
         ip: ip,
         port: port,
         startup_log: false},
        id: ip
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    port
  end
end
