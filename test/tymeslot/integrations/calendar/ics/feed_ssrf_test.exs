defmodule IcsFeedSsrfPrivateResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts),
    do: {:error, "URL resolves to a private or local network address"}
end

defmodule IcsFeedSsrfPermissiveResolver do
  @moduledoc false
  @behaviour Tymeslot.Security.DnsResolutionBehaviour

  @impl Tymeslot.Security.DnsResolutionBehaviour
  def check_private_ip(_url, _opts), do: :ok
end

defmodule Tymeslot.Integrations.Calendar.Ics.FeedSsrfTest do
  @moduledoc """
  Covers the SSRF-blocked and transport-failure branches of
  `Feed.fetch_events/2`'s `fetch_body/3`, which `FeedTest` deliberately
  leaves to this module.

  Mirrors `Tymeslot.Integrations.Calendar.CalDAV.HttpSsrfTest`: the blocking
  tests pin the environment to `:prod` (the condition under which
  `SsrfGuard` is active) and inject a DNS resolver so both a literal
  private/link-local target and a public-looking host that resolves to one
  are exercised without any disallowed network access.
  """

  use Tymeslot.HttpTransportCase, async: true

  @moduletag :integrations
  @moduletag :security

  alias Tymeslot.Integrations.Calendar.Ics.Feed

  describe "fetch_events/2 SSRF blocking" do
    setup do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      :ok
    end

    test "blocks a link-local target without making a request" do
      ReqTest.stub(:tymeslot_http, fn _conn ->
        flunk("network request must not reach the feed host — SSRF guard was bypassed")
      end)

      assert {:error, {:blocked, _reason}} =
               Feed.fetch_events("http://169.254.169.254/feed.ics")
    end

    test "blocks a private-network target without making a request" do
      ReqTest.stub(:tymeslot_http, fn _conn ->
        flunk("network request must not reach the feed host — SSRF guard was bypassed")
      end)

      assert {:error, {:blocked, _reason}} = Feed.fetch_events("http://10.0.0.5/cal.ics")
    end

    test "blocks a public host whose DNS resolves to a private address" do
      with_scoped_config(:tymeslot, :dns_resolver_module, IcsFeedSsrfPrivateResolver)

      ReqTest.stub(:tymeslot_http, fn _conn ->
        flunk("network request must not reach the feed host — SSRF guard was bypassed")
      end)

      assert {:error, {:blocked, _reason}} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    test "refuses a redirect from a public host to an internal address on the hop" do
      with_scoped_config(:tymeslot, :dns_resolver_module, IcsFeedSsrfPermissiveResolver)

      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "http://169.254.169.254/latest/meta-data/")
          |> Conn.send_resp(302, "")
        end,
        fn _conn ->
          flunk("redirect target must be re-validated — it must never reach the internal host")
        end
      )

      assert {:error, {:blocked, _reason}} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end

    # The exemption lifts the port rule only; the hop is still re-validated.
    test "refuses an exempt subscription's redirect to an internal address on the hop" do
      with_scoped_config(:tymeslot, :dns_resolver_module, IcsFeedSsrfPermissiveResolver)

      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "http://169.254.169.254:9443/latest/meta-data/")
          |> Conn.send_resp(302, "")
        end,
        fn _conn ->
          flunk("redirect target must be re-validated — it must never reach the internal host")
        end
      )

      assert {:error, {:blocked, reason}} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics",
                 redirect_port_rule_exempt: true
               )

      refute reason == :port
    end
  end

  describe "fetch_events/2 and the integration port rule" do
    setup do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      with_scoped_config(:tymeslot, :dns_resolver_module, IcsFeedSsrfPermissiveResolver)
      :ok
    end

    # The port rule applies where an address is entered. A feed saved on such
    # a port before the rule keeps syncing, so the request still goes out.
    test "still fetches the feed" do
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        send(test_pid, {:fetched_port, conn.port})
        Conn.send_resp(conn, 200, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n")
      end)

      assert {:ok, _events, []} = Feed.fetch_events("https://feeds.example.com:25/calendar.ics")
      assert_received {:fetched_port, 25}
    end

    # A hop that stays on the saved feed's own host and port is the same
    # server, so a feed saved on such a port keeps syncing when it moves.
    test "follows a redirect within the feed's own host and port" do
      test_pid = self()

      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "/moved.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn ->
          send(test_pid, {:fetched, conn.port, conn.request_path})
          Conn.send_resp(conn, 200, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n")
        end
      )

      assert {:ok, _events, []} = Feed.fetch_events("https://feeds.example.com:25/calendar.ics")
      assert_received {:fetched, 25, "/moved.ics"}
    end

    # A redirect names an address nobody saved, so each hop is held to the
    # rule: a feed saved on 443 cannot bounce the sync onto a mail port.
    test "refuses a redirect to such a port without following it" do
      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "https://feeds.example.com:25/calendar.ics")
          |> Conn.send_resp(302, "")
        end,
        fn _conn -> flunk("a redirect to a refused port must not be followed") end
      )

      assert {:error, {:blocked, :port} = reason} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")

      assert Feed.error_message(reason) =~ "redirects to a port Tymeslot does not connect to"
      refute Feed.error_message(reason) =~ "blocked address"
    end

    # A subscription saved before the rule may depend on such a redirect, to
    # another server, and is not held to it.
    test "follows an exempt subscription's redirect to such a port on another host" do
      test_pid = self()

      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "https://cdn.example.net:9443/calendar.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn ->
          send(test_pid, {:fetched, conn.host, conn.port})
          Conn.send_resp(conn, 200, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n")
        end
      )

      assert {:ok, _events, []} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics",
                 redirect_port_rule_exempt: true
               )

      assert_received {:fetched, "cdn.example.net", 9443}
    end

    test "follows a redirect to an allowed port" do
      test_pid = self()

      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "https://feeds.example.com:8443/calendar.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn ->
          send(test_pid, {:fetched_port, conn.port})
          Conn.send_resp(conn, 200, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n")
        end
      )

      assert {:ok, _events, []} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
      assert_received {:fetched_port, 8443}
    end

    test "follows a redirect to such a port once private addresses are allowed" do
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)
      test_pid = self()

      stub_sequential(
        fn conn ->
          conn
          |> Conn.put_resp_header("location", "https://feeds.example.com:25/calendar.ics")
          |> Conn.send_resp(302, "")
        end,
        fn conn ->
          send(test_pid, {:fetched_port, conn.port})
          Conn.send_resp(conn, 200, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n")
        end
      )

      assert {:ok, _events, []} = Feed.fetch_events("https://feeds.example.com/calendar.ics")
      assert_received {:fetched_port, 25}
    end
  end

  describe "fetch_events/2 transport failure" do
    test "reports a connection failure as a transport error" do
      ReqTest.stub(:tymeslot_http, fn conn ->
        ReqTest.transport_error(conn, :econnrefused)
      end)

      assert {:error, {:transport, _reason}} =
               Feed.fetch_events("https://feeds.example.com/calendar.ics")
    end
  end
end
