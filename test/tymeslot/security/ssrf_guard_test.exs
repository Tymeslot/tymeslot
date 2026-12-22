# Defined above the test module: an async module starts running as soon as it
# is compiled, before the rest of its file.
defmodule SsrfGuardOkResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts), do: :ok
end

defmodule SsrfGuardPrivateResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts),
    do: {:error, "URL resolves to a private or local network address"}
end

defmodule SsrfGuardResolvingResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts), do: :ok

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def resolve_public(_url, _opts), do: {:ok, [{93, 184, 216, 34}]}
end

defmodule SsrfGuardInternalResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts), do: :ok

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def resolve_internal(_url, _opts), do: {:ok, [{172, 18, 0, 5}]}
end

defmodule SsrfGuardPublicInternalResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts), do: :ok

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def resolve_internal(_url, _opts),
    do: {:error, "Plain http to an internal name must resolve to a private network address"}
end

defmodule Tymeslot.Security.SsrfGuardTest do
  @moduledoc """
  Tests `Tymeslot.Security.SsrfGuard` — the request-time SSRF gate applied to
  outbound requests to user-supplied hosts (CalDAV servers, self-hosted
  MiroTalk). Enforcement is gated to `:prod`; self-hosters opt out via the
  `:allow_private_ips_for_calendar` config or an explicit `allow_private: true`.
  """

  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Security.SsrfGuard
  alias Tymeslot.Test.LogCapture

  describe "validate_pinned/2" do
    test "returns the addresses it approved so the connect can be pinned to one" do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardResolvingResolver)

      assert {:ok, [{93, 184, 216, 34}]} =
               SsrfGuard.validate_pinned("https://caldav.example.com/dav/")
    end

    test "returns no addresses when the request was permitted without resolving" do
      # Nothing was looked up, so there is nothing to pin to — the caller must
      # fall back to connecting by hostname rather than inventing an address.
      with_scoped_config(:tymeslot, :environment, :dev)

      assert {:ok, []} = SsrfGuard.validate_pinned("https://caldav.example.com/dav/")
    end

    test "falls back to a hostname verdict when the resolver cannot return addresses" do
      # Resolvers predating `resolve_public/2` (test doubles, mostly) still get
      # to make the verdict; their requests simply go unpinned.
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardOkResolver)

      assert {:ok, []} = SsrfGuard.validate_pinned("https://caldav.example.com/dav/")

      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPrivateResolver)

      assert {:error, _reason} = SsrfGuard.validate_pinned("https://caldav.example.com/dav/")
    end
  end

  describe "validate_pinned/2 for plain http to an internal name, with private addresses allowed" do
    # The https rule accepts `http://nextcloud` on the name's shape alone once
    # private addresses are allowed. The shape can lie (a resolver search
    # domain, a public `.lan`), and the request would carry credentials in
    # clear text, so the guard confirms the name really is private.
    setup do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)
      :ok
    end

    test "pins to the private addresses a single-label or internal-suffix name resolves to" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardInternalResolver)

      for url <- ["http://nextcloud/remote.php/dav", "http://talk.lan:8080", "http://cloud.local"] do
        assert {url, {:ok, [{172, 18, 0, 5}]}} == {url, SsrfGuard.validate_pinned(url)}
      end
    end

    test "refuses a name that resolves to a public address" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPublicInternalResolver)

      assert {:error, _reason} = SsrfGuard.validate_pinned("http://nextcloud/remote.php/dav")

      assert {:error, _reason} =
               SsrfGuard.validate_pinned("http://talk.lan", allow_private: true)
    end

    test "refuses when the resolver cannot confirm the name is internal" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardOkResolver)

      assert {:error, :internal_name_unverified} =
               SsrfGuard.validate_pinned("http://nextcloud/remote.php/dav")
    end

    test "leaves https, localhost and address literals to the opt-out without resolving" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPublicInternalResolver)

      for url <- [
            "https://nextcloud/remote.php/dav",
            "http://localhost:8080",
            "http://172.18.0.5",
            "http://[fd00::5]",
            "http://cloud.example.com"
          ] do
        assert {url, {:ok, []}} == {url, SsrfGuard.validate_pinned(url)}
      end
    end

    test "is not applied outside production" do
      with_scoped_config(:tymeslot, :environment, :dev)
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPublicInternalResolver)

      assert {:ok, []} = SsrfGuard.validate_pinned("http://nextcloud/remote.php/dav")
    end
  end

  describe "validate/2 (non-production)" do
    setup do
      with_scoped_config(:tymeslot, :environment, :test)
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPrivateResolver)
      :ok
    end

    test "permits loopback so dev/test can target local containers" do
      assert :ok = SsrfGuard.validate("http://127.0.0.1:8800/dav.php")
    end

    test "permits a host that would resolve private, without consulting DNS" do
      assert :ok = SsrfGuard.validate("https://internal.example.com/")
    end
  end

  describe "validate/2 (production)" do
    setup do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      :ok
    end

    test "permits a public host" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardOkResolver)
      assert :ok = SsrfGuard.validate("https://caldav.example.com/")
    end

    test "blocks a private IP literal before DNS resolution" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardOkResolver)
      assert {:error, _reason} = SsrfGuard.validate("http://10.0.0.1/dav.php")
    end

    test "blocks the cloud-metadata endpoint" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardOkResolver)
      assert {:error, _reason} = SsrfGuard.validate("http://169.254.169.254/latest/meta-data/")
    end

    test "blocks a host whose DNS resolves to a private address (rebinding)" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPrivateResolver)
      assert {:error, _reason} = SsrfGuard.validate("https://rebind.example.com/")
    end

    test "blocks IPv6 loopback" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardOkResolver)
      assert {:error, _reason} = SsrfGuard.validate("http://[::1]/dav.php")
    end

    test "self-host bypass via :allow_private_ips_for_calendar config permits private hosts" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPrivateResolver)
      assert :ok = SsrfGuard.validate("http://10.0.0.1/dav.php")
    end

    test "explicit allow_private: true opt overrides the default and permits private hosts" do
      with_scoped_config(:tymeslot, :dns_resolver_module, SsrfGuardPrivateResolver)
      assert :ok = SsrfGuard.validate("http://10.0.0.1/dav.php", allow_private: true)
    end
  end

  describe "validate_port/2 (production)" do
    setup do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      :ok
    end

    test "refuses a public host on a mail or database port, naming the ports allowed" do
      for url <- ["https://victim.example:25/", "https://cache.example.com:6379"] do
        assert {:error, message} = SsrfGuard.validate_port(url)
        assert message =~ "80, 443, 2079-2080, 5000-5001, 5232, 8000-8999"
      end
    end

    test "accepts the web ports and the self-hosted range" do
      for url <- [
            "https://caldav.example.com:443/dav/",
            "https://radicale.example.com:5232/",
            "https://cpanel.example.com:2080/calendars/",
            "https://nas.example.com:5001/caldav/",
            "https://nextcloud.example.com:8080/remote.php/dav",
            "http://baikal.example.com:80/dav.php",
            "https://baikal.example.com:8999/"
          ] do
        assert {url, :ok} == {url, SsrfGuard.validate_port(url)}
      end
    end

    test "accepts an address that names no port" do
      assert :ok = SsrfGuard.validate_port("https://caldav.example.com/dav/")
      assert :ok = SsrfGuard.validate_port("http://caldav.example.com/dav/")
    end

    test "accepts the ports the operator adds, and names them when refusing" do
      with_scoped_config(:tymeslot, :extra_integration_ports, [3000..3000, 9000..9100])

      assert :ok = SsrfGuard.validate_port("https://mirotalk.example.com:3000")
      assert :ok = SsrfGuard.validate_port("https://talk.example.com:9050")
      assert {:error, message} = SsrfGuard.validate_port("https://talk.example.com:9101")
      assert message =~ "8000-8999, 3000, 9000-9100"
    end

    test "logs the refused port and the host's fingerprint, never the address" do
      LogCapture.attach(scope: :test)

      assert {:error, _message} =
               SsrfGuard.validate_port("https://user:secret@victim.example:25/token-abc")

      event = LogCapture.await_log("refused for its port")

      assert LogCapture.user_metadata(event)[:port] == 25
      assert LogCapture.user_metadata(event)[:host] == Redactor.fingerprint("victim.example")
      refute LogCapture.dump(event) =~ "victim.example"
      refute LogCapture.dump(event) =~ "secret"
      refute LogCapture.dump(event) =~ "token-abc"
    end

    test "passes the saved address's own host and port, whatever the path" do
      saved = "https://dav.example.com:25/"

      assert :ok = SsrfGuard.validate_port("https://DAV.example.com:25/dav/me/", saved: saved)

      assert {:error, _message} =
               SsrfGuard.validate_port("https://other.example.com:25/", saved: saved)

      assert {:error, _message} =
               SsrfGuard.validate_port("https://dav.example.com:6379/", saved: saved)
    end

    test "is skipped under the calendar private-address opt-out" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)

      assert :ok = SsrfGuard.validate_port("https://victim.example:25/")
    end

    test "is skipped when the caller passes its subsystem's opt-out" do
      assert :ok = SsrfGuard.validate_port("https://victim.example:25/", allow_private: true)

      assert {:error, _message} =
               SsrfGuard.validate_port("https://victim.example:25/", allow_private: false)
    end
  end

  describe "validate_port/2 (non-production)" do
    test "accepts any port, so dev and test can reach local containers" do
      with_scoped_config(:tymeslot, :environment, :test)

      assert :ok = SsrfGuard.validate_port("http://localhost:25/")
    end
  end

  describe "parse_ports!/1" do
    test "reads ports and ranges, ignoring spaces and empty entries" do
      assert SsrfGuard.parse_ports!(" 3000, 9000-9100,,") == [3000..3000, 9000..9100]
    end

    test "raises on an entry that is not a port or an ascending range" do
      for spec <- ["http", "70000", "9100-9000", "0", "3000-"] do
        assert_raise ArgumentError, ~r/EXTRA_INTEGRATION_PORTS/, fn ->
          SsrfGuard.parse_ports!(spec)
        end
      end
    end
  end
end
