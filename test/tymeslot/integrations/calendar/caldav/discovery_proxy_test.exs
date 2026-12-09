defmodule Tymeslot.Integrations.Calendar.CalDAV.DiscoveryProxyTest do
  @moduledoc """
  Discovering the calendars other people delegated to the connected account
  through the calendarserver.org proxy extension, alongside its own.

  The stub server is shaped like Nextcloud (sabre/dav). Baïkal answers the
  same way; Zimbra's and iCloud's answers are not verified against a live
  server.
  """
  use Tymeslot.HttpTransportCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  import Tymeslot.CalDAVTestHelpers

  alias Tymeslot.Integrations.Calendar.CalDAV.{Discovery, XmlHandler}

  # The guessed discovery path for this client is `/calendars/bob/`, which the
  # RFC 4791 tests leave unrouted so that it 404s.
  @client %{
    base_url: "https://dav.example.com",
    username: "bob",
    password: "pass",
    calendar_paths: [],
    provider: :caldav
  }

  @bob "/remote.php/dav/principals/users/bob/"
  @bob_home "/remote.php/dav/calendars/bob/"
  @alice "/remote.php/dav/principals/users/alice/"
  @alice_home "/remote.php/dav/calendars/alice/"
  @carol "/remote.php/dav/principals/users/carol/"
  @carol_home "/remote.php/dav/calendars/carol/"

  @read_write ["read", "write"]

  describe "discover_calendars/2 through the RFC 4791 chain" do
    test "lists the calendars delegated for writing and for reading after the account's own" do
      serve(rfc4791_routes())

      assert {:ok, [bob, alice, carol]} =
               Discovery.discover_calendars(@client, skip_breaker: true)

      assert {bob.path, bob.owner_name, bob.owner_address, bob.read_only} ==
               {@bob_home <> "personal/", nil, nil, false}

      assert {alice.path, alice.owner_name, alice.owner_address, alice.read_only} ==
               {@alice_home <> "personal/", "Alice", "alice@example.com", false}

      # Carol's privilege set grants write, but she delegated for reading only.
      assert {carol.path, carol.owner_name, carol.owner_address, carol.read_only} ==
               {@carol_home <> "personal/", "Carol", nil, true}
    end

    test "names a delegator without a display name by the last segment of the principal" do
      serve(%{
        rfc4791_routes()
        | {:principal_props, @alice} =>
            delegator_principal_xml(@alice, "", @alice_home, "alice@example.com")
      })

      assert {:ok, [_bob, alice, _carol]} =
               Discovery.discover_calendars(@client, skip_breaker: true)

      assert alice.owner_name == "alice"
    end

    test "skips a delegator whose home cannot be listed" do
      serve(%{rfc4791_routes() | {:listing, @alice_home} => 403})

      assert {:ok, calendars} = Discovery.discover_calendars(@client, skip_breaker: true)
      assert Enum.map(calendars, & &1.owner_name) == [nil, "Carol"]
    end

    test "skips a delegator whose principal names no calendar home" do
      serve(Map.delete(rfc4791_routes(), {:principal_props, @alice}))

      assert {:ok, calendars} = Discovery.discover_calendars(@client, skip_breaker: true)
      assert Enum.map(calendars, & &1.owner_name) == [nil, "Carol"]
    end

    test "lists a calendar reachable both ways once, as the account's own" do
      # Shared into Bob's own home as well as reachable through Alice's
      # delegation; the two hrefs differ only in percent-encoding.
      serve(%{
        rfc4791_routes()
        | {:listing, @bob_home} =>
            calendar_listing_xml(@bob_home, [
              {@bob_home <> "personal/", "Personal", @read_write},
              {@alice_home <> "team%20plans/", "Team plans", @read_write}
            ]),
          {:listing, @alice_home} =>
            calendar_listing_xml(@alice_home, [
              {@alice_home <> "team plans/", "Team plans", @read_write}
            ])
      })

      assert {:ok, calendars} = Discovery.discover_calendars(@client, skip_breaker: true)

      assert Enum.map(calendars, &{&1.path, &1.owner_name}) == [
               {@bob_home <> "personal/", nil},
               {@alice_home <> "team%20plans/", nil},
               {@carol_home <> "personal/", "Carol"}
             ]
    end

    test "asks at most twenty delegators, those delegated for writing first" do
      writers = for n <- 1..21, do: "/remote.php/dav/principals/users/writer#{n}/"

      serve(%{rfc4791_routes() | {:proxy, @bob} => proxy_for_xml(writers, [@carol])})

      assert {:ok, [_bob]} = Discovery.discover_calendars(@client, skip_breaker: true)

      asked = drain_requests(:principal_props)
      assert asked == Enum.take(writers, 20)
    end
  end

  describe "discover_calendars/2 through the guessed path" do
    test "the guessed-URL path also finds delegated calendars" do
      serve(guessed_path_routes())

      assert {:ok, calendars} = Discovery.discover_calendars(@client, skip_breaker: true)

      assert Enum.map(calendars, &{&1.path, &1.owner_name, &1.read_only}) == [
               {@bob_home <> "personal/", nil, false},
               {@alice_home <> "personal/", "Alice", false},
               {@carol_home <> "personal/", "Carol", true}
             ]
    end

    test "costs at most two extra requests when nobody delegated to the account" do
      serve(%{guessed_path_routes() | {:proxy, @bob} => proxy_for_xml([], [])})

      assert {:ok, [_bob]} = Discovery.discover_calendars(@client, skip_breaker: true)

      assert drain_requests() == [
               {:listing, "/calendars/bob/"},
               {:principal, "/"},
               {:proxy, @bob}
             ]
    end
  end

  describe "a server without the proxy extension" do
    for {label, answer} <- [
          {"a 404 propstat", :not_found_propstat},
          {"HTTP 403", 403},
          {"HTTP 501", 501},
          {"HTTP 401", 401}
        ] do
      test "lists the account's own calendars unchanged when the proxy request draws #{label}" do
        answer =
          case unquote(answer) do
            :not_found_propstat -> proxy_for_not_found_xml()
            status -> status
          end

        routes = rfc4791_routes()
        serve(%{routes | {:proxy, @bob} => answer})

        assert Discovery.discover_calendars(@client, skip_breaker: true) ==
                 XmlHandler.parse_calendar_discovery(routes[{:listing, @bob_home}])
      end
    end

    test "lists the account's own calendars unchanged when no principal answers on the guessed path" do
      routes = Map.delete(guessed_path_routes(), {:principal, "/"})
      serve(routes)

      assert Discovery.discover_calendars(@client, skip_breaker: true) ==
               XmlHandler.parse_calendar_discovery(routes[{:listing, "/calendars/bob/"}])
    end
  end

  defp rfc4791_routes do
    %{
      {:principal, "/"} => principal_xml(@bob),
      {:principal_props, @bob} => calendar_home_set_xml(@bob_home),
      {:listing, @bob_home} =>
        calendar_listing_xml(@bob_home, [{@bob_home <> "personal/", "Personal", @read_write}]),
      {:proxy, @bob} => proxy_for_xml([@alice], [@carol]),
      {:principal_props, @alice} =>
        delegator_principal_xml(@alice, "Alice", @alice_home, "alice@example.com"),
      {:listing, @alice_home} =>
        calendar_listing_xml(@alice_home, [{@alice_home <> "personal/", "Personal", @read_write}]),
      {:principal_props, @carol} => delegator_principal_xml(@carol, "Carol", @carol_home, nil),
      {:listing, @carol_home} =>
        calendar_listing_xml(@carol_home, [{@carol_home <> "personal/", "Personal", @read_write}])
    }
  end

  defp guessed_path_routes do
    rfc4791_routes()
    |> Map.delete({:principal_props, @bob})
    |> Map.put({:listing, "/calendars/bob/"}, rfc4791_routes()[{:listing, @bob_home}])
    |> Map.delete({:listing, @bob_home})
  end

  # Answers each PROPFIND by what it asks for and where, and reports every
  # request to the test. Anything unrouted 404s.
  defp serve(routes) do
    test = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      key = {request_kind(body), conn.request_path}
      send(test, {:dav_request, key})

      case Map.get(routes, key, 404) do
        status when is_integer(status) ->
          Conn.send_resp(conn, status, "")

        xml ->
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(207, xml)
      end
    end)
  end

  defp request_kind(body) do
    cond do
      body =~ "current-user-principal" -> :principal
      body =~ "calendar-proxy-write-for" -> :proxy
      body =~ "calendar-home-set" -> :principal_props
      true -> :listing
    end
  end

  defp drain_requests do
    receive do
      {:dav_request, key} -> [key | drain_requests()]
    after
      0 -> []
    end
  end

  defp drain_requests(kind) do
    for {^kind, path} <- drain_requests(), path not in [@bob], do: path
  end
end
