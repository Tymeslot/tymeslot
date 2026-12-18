defmodule TymeslotWeb.EndpointRemoteIpTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :security
  @moduletag :infrastructure

  import Tymeslot.ConfigTestHelpers

  # Requests go through the whole endpoint, so these pin what the `RemoteIp`
  # plug is actually given rather than what `RemoteIp.from/2` does with options
  # a test hands it. `build_conn/0` connects from 127.0.0.1, which stands in for
  # the reverse proxy in front of the release.

  defp remote_ip_for(conn, headers) do
    headers
    |> Enum.reduce(conn, fn {name, value}, acc -> put_req_header(acc, name, value) end)
    |> get("/healthcheck")
    |> Map.fetch!(:remote_ip)
  end

  # The peer is what Bandit reports before `RemoteIp` runs: the reverse proxy's
  # address behind one, the visitor's own when the port is published straight
  # to the internet.
  defp remote_ip_from(peer, headers),
    do: remote_ip_for(%{build_conn() | remote_ip: peer}, headers)

  test "resolves the visitor from x-forwarded-for behind a local proxy", %{conn: conn} do
    assert remote_ip_for(conn, [{"x-forwarded-for", "203.0.113.9, 10.0.0.1"}]) ==
             {203, 0, 113, 9}
  end

  test "ignores forwarded headers the socket path does not read", %{conn: conn} do
    # Both are in RemoteIp's default header list. A client whose proxy passes
    # them through could otherwise choose its own rate-limit key.
    assert remote_ip_for(conn, [{"x-client-ip", "198.51.100.7"}]) == {127, 0, 0, 1}
    assert remote_ip_for(conn, [{"forwarded", "for=198.51.100.7"}]) == {127, 0, 0, 1}
  end

  test "treats a private forwarded address as a proxy hop by default", %{conn: conn} do
    with_scoped_config(:tymeslot, :trust_private_client_ips, false)

    assert remote_ip_for(conn, [{"x-forwarded-for", "192.168.1.10"}]) == {127, 0, 0, 1}
  end

  test "TRUST_PRIVATE_CLIENT_IPS gives LAN visitors their own address", %{conn: conn} do
    with_scoped_config(:tymeslot, :trust_private_client_ips, true)

    assert remote_ip_for(conn, [{"x-forwarded-for", "192.168.1.10"}]) == {192, 168, 1, 10}

    assert remote_ip_for(build_conn(), [{"x-forwarded-for", "fd00::11"}]) ==
             {0xFD00, 0, 0, 0, 0, 0, 0, 0x11}
  end

  # The table from issue #192: a CDN edge appends the visitor to
  # X-Forwarded-For and the reverse proxy names the edge in X-Real-IP. Headers
  # are put in the order listed, which is the order `RemoteIp` reads them.
  @edge_table [
    {[{"x-forwarded-for", "198.51.100.7"}, {"x-real-ip", "172.68.1.1"}], {198, 51, 100, 7}},
    {[{"x-real-ip", "172.68.1.1"}, {"x-forwarded-for", "198.51.100.7"}], {198, 51, 100, 7}},
    {[{"x-forwarded-for", "203.0.113.9"}], {203, 0, 113, 9}}
  ]

  test "TRUSTED_PROXIES skips the edge, whatever order the headers arrive in" do
    with_scoped_config(:tymeslot, :trusted_proxies, ["172.64.0.0/13"])

    for {headers, visitor} <- @edge_table do
      assert remote_ip_for(build_conn(), headers) == visitor, inspect(headers)
    end
  end

  test "without TRUSTED_PROXIES the edge in x-real-ip wins", %{conn: conn} do
    with_scoped_config(:tymeslot, :trusted_proxies, [])

    assert remote_ip_for(conn, [{"x-forwarded-for", "198.51.100.7"}, {"x-real-ip", "172.68.1.1"}]) ==
             {172, 68, 1, 1}
  end

  describe "a forwarded header from the connecting peer" do
    test "is ignored from a public peer, which keeps its own address" do
      assert remote_ip_from({198, 51, 100, 20}, [{"x-forwarded-for", "203.0.113.9"}]) ==
               {198, 51, 100, 20}

      assert remote_ip_from({198, 51, 100, 20}, [{"x-real-ip", "203.0.113.9"}]) ==
               {198, 51, 100, 20}
    end

    test "is ignored from a public peer on a dual-stack listener" do
      mapped = {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6414}

      assert remote_ip_from(mapped, [{"x-forwarded-for", "203.0.113.9"}]) == mapped
    end

    test "is ignored from a carrier-grade NAT peer outside TRUSTED_PROXIES" do
      with_scoped_config(:tymeslot, :trusted_proxies, [])

      assert remote_ip_from({100, 64, 0, 7}, [{"x-real-ip", "203.0.113.9"}]) == {100, 64, 0, 7}
    end

    test "is honoured from a reverse proxy on a Docker network" do
      assert remote_ip_from({172, 18, 0, 1}, [{"x-forwarded-for", "203.0.113.9"}]) ==
               {203, 0, 113, 9}

      assert remote_ip_from({0, 0, 0, 0, 0, 0xFFFF, 0xAC12, 0x0001}, [
               {"x-forwarded-for", "203.0.113.9"}
             ]) == {203, 0, 113, 9}

      assert remote_ip_from({0xFD00, 0, 0, 0, 0, 0, 0, 1}, [{"x-forwarded-for", "203.0.113.9"}]) ==
               {203, 0, 113, 9}
    end

    test "is honoured from a public peer in TRUSTED_PROXIES" do
      with_scoped_config(:tymeslot, :trusted_proxies, ["100.64.0.0/10", "172.64.0.0/13"])

      assert remote_ip_from({100, 64, 0, 7}, [{"x-real-ip", "203.0.113.9"}]) == {203, 0, 113, 9}

      assert remote_ip_from({172, 68, 1, 1}, [{"x-forwarded-for", "203.0.113.9"}]) ==
               {203, 0, 113, 9}
    end

    test "is ignored from a private peer with TRUST_PRIVATE_PEERS off" do
      with_scoped_config(:tymeslot, :trust_private_peers, false)

      assert remote_ip_from({172, 17, 0, 1}, [{"x-forwarded-for", "203.0.113.9"}]) ==
               {172, 17, 0, 1}

      assert remote_ip_from({127, 0, 0, 1}, [{"x-forwarded-for", "203.0.113.9"}]) ==
               {203, 0, 113, 9}
    end

    test "cannot get another visitor banned by naming them" do
      victim = "203.0.113.9"
      attacker = {198, 51, 100, 20}

      for path <- ~w(/wp-login.php /.env /.git/config /phpmyadmin/ /index.asp) do
        %{build_conn() | remote_ip: attacker}
        |> put_req_header("x-forwarded-for", victim)
        |> get(path)
      end

      victim_via_proxy =
        build_conn()
        |> put_req_header("x-forwarded-for", victim)
        |> get("/")

      assert victim_via_proxy.status != 429
      assert get(%{build_conn() | remote_ip: attacker}, "/").status == 429
    end
  end
end
