defmodule Tymeslot.Security.DnsResolutionTest do
  use ExUnit.Case, async: true
  @moduletag :security

  alias Tymeslot.Security.DnsResolution

  # An absolute name (the trailing dot) under `.invalid`, which RFC 6761
  # reserves never to resolve. Without the dot a resolver appends its search
  # domains first, and a network whose search domain answers every name (a
  # hotspot, a captive portal) would resolve it. The reason is left open: an
  # answer of NXDOMAIN and no DNS at all are both a name that did not resolve.
  @unresolvable "this-host-definitely-does-not-exist.invalid."

  describe "check_private_ip/2" do
    test "rejects localhost by hostname" do
      assert {:error, _msg} = DnsResolution.check_private_ip("https://localhost/hook", [])
    end

    test "rejects loopback IP literal" do
      assert {:error, _msg} = DnsResolution.check_private_ip("https://127.0.0.1/hook", [])
    end

    test "rejects private IPv4 literals" do
      for url <- [
            "https://10.0.0.1/hook",
            "https://172.16.0.1/hook",
            "https://192.168.1.1/hook",
            "https://169.254.169.254/hook"
          ] do
        assert {:error, _msg} = DnsResolution.check_private_ip(url, []),
               "expected #{url} to be rejected"
      end
    end

    test "allows public IP literals" do
      assert :ok = DnsResolution.check_private_ip("https://8.8.8.8/hook", [])
    end

    test "returns error for URLs with no host" do
      assert {:error, _msg} = DnsResolution.check_private_ip("https:///path", [])
    end

    test "reports a name that does not resolve as unresolved, not as private" do
      assert {:error, {:unresolved, _reason}} =
               DnsResolution.check_private_ip("https://#{@unresolvable}/hook", [])
    end
  end

  describe "resolve_internal/2" do
    test "returns the addresses of a name that resolves only to loopback" do
      assert {:ok, [_first | _rest] = addresses} =
               DnsResolution.resolve_internal("http://localhost/dav", [])

      assert Enum.all?(addresses, &(&1 in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]))
    end

    test "returns private addresses" do
      assert {:ok, [{192, 168, 1, 20}]} =
               DnsResolution.resolve_internal("http://192.168.1.20/dav", [])
    end

    test "refuses a public address" do
      assert {:error, message} = DnsResolution.resolve_internal("http://8.8.8.8/dav", [])
      assert message =~ "private network address"
    end

    test "reports a name that does not resolve as unresolved" do
      assert {:error, {:unresolved, _reason}} =
               DnsResolution.resolve_internal("http://#{@unresolvable}/dav", [])
    end

    test "refuses a URL with no host" do
      assert {:error, _message} = DnsResolution.resolve_internal("http:///dav", [])
    end
  end
end
