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

  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.CalDAV.{Discovery, XmlHandler}
  alias Tymeslot.Integrations.Calendar.CalendarEntry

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

    test "lists a delegated calendar whose href the account's own home already lists once" do
      # The same href in Bob's own listing and in Alice's, differing only in
      # percent-encoding.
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
      assert Enum.sort(asked) == Enum.sort(Enum.take(writers, 20))
    end

    test "keeps the known calendars of a delegator past the twentieth" do
      writers = for n <- 1..20, do: "/remote.php/dav/principals/users/writer#{n}/"
      serve(%{rfc4791_routes() | {:proxy, @bob} => proxy_for_xml(writers ++ [@alice], [])})

      assert {:ok, [_bob, kept]} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert {kept.path, kept.owner_name} == {@alice_home <> "personal/", "Alice"}
    end

    test "records the delegator on each delegated calendar" do
      serve(rfc4791_routes())

      assert {:ok, [bob, alice, carol]} =
               Discovery.discover_calendars(@client, skip_breaker: true)

      assert {bob.owner_principal, alice.owner_principal, carol.owner_principal} ==
               {nil, @alice, @carol}

      assert {:ok, dumped} = CalendarEntry.dump(alice)
      assert {:ok, %CalendarEntry{owner_principal: @alice}} = CalendarEntry.cast(dumped)
    end
  end

  describe "a rediscovery keeps the delegated calendars it cannot confirm" do
    test "when the delegator's home does not answer" do
      serve(%{rfc4791_routes() | {:listing, @alice_home} => 503})

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, &{&1.path, &1.owner_name, &1.selected}) == [
               {@bob_home <> "personal/", nil, false},
               {@carol_home <> "personal/", "Carol", false},
               {@alice_home <> "personal/", "Alice", false}
             ]
    end

    test "when the delegator's principal does not answer" do
      serve(%{rfc4791_routes() | {:principal_props, @alice} => 503})

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, & &1.owner_name) == [nil, "Carol", "Alice"]
    end

    test "when the proxy request fails" do
      serve(%{rfc4791_routes() | {:proxy, @bob} => 503})

      known = [alice_calendar(), carol_calendar()]
      assert {:ok, calendars} = Discovery.discover_calendars(knowing(known), skip_breaker: true)
      assert Enum.map(calendars, & &1.owner_name) == [nil, "Alice", "Carol"]
    end

    test "when the account's own principal does not answer" do
      serve(Map.delete(guessed_path_routes(), {:principal, "/"}))

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, & &1.owner_name) == [nil, "Alice"]
    end

    # Alice's home never answers, so however far the step got by the
    # deadline (the delegations unread, or Alice unanswered), she is kept, and
    # the discovery returns only because the deadline cut her request off.
    test "when the delegator has not answered by the deadline" do
      with_scoped_config(:tymeslot, :caldav_proxy_deadline_ms, 100)

      serve(%{
        rfc4791_routes()
        | {:proxy, @bob} => proxy_for_xml([@alice], []),
          {:listing, @alice_home} => :no_answer
      })

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, &{&1.path, &1.owner_name}) == [
               {@bob_home <> "personal/", nil},
               {@alice_home <> "personal/", "Alice"}
             ]
    end

    test "when the delegations have not been read by the deadline" do
      with_scoped_config(:tymeslot, :caldav_proxy_deadline_ms, 100)
      serve(%{rfc4791_routes() | {:proxy, @bob} => :no_answer})

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, & &1.owner_name) == [nil, "Alice"]
    end

    test "when the account's own principal has not answered by the deadline" do
      with_scoped_config(:tymeslot, :caldav_proxy_deadline_ms, 100)
      serve(%{guessed_path_routes() | {:principal, "/"} => :no_answer})

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, & &1.owner_name) == [nil, "Alice"]
    end

    test "but lists nothing it was not already told about" do
      serve(%{rfc4791_routes() | {:listing, @alice_home} => 503})

      assert {:ok, calendars} = Discovery.discover_calendars(@client, skip_breaker: true)
      assert Enum.map(calendars, & &1.owner_name) == [nil, "Carol"]
    end
  end

  describe "a rediscovery leaves out the delegated calendars the server says are gone" do
    # Carol is still named but cannot be placed: her principal names no
    # calendar home, as a Nextcloud room's does not.
    test "a withdrawn delegator's, while another delegator cannot be placed" do
      routes = %{rfc4791_routes() | {:proxy, @bob} => proxy_for_xml([], [@carol])}
      serve(Map.delete(routes, {:principal_props, @carol}))

      known = [alice_calendar(), carol_calendar()]
      assert {:ok, calendars} = Discovery.discover_calendars(knowing(known), skip_breaker: true)

      assert Enum.map(calendars, & &1.owner_name) == [nil, "Carol"]
    end

    test "a withdrawn delegator's, while other delegators are past the twentieth" do
      writers = for n <- 1..21, do: "/remote.php/dav/principals/users/writer#{n}/"
      serve(%{rfc4791_routes() | {:proxy, @bob} => proxy_for_xml(writers, [])})

      assert {:ok, [_bob]} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)
    end

    test "a delegator the proxy answer no longer names" do
      serve(%{rfc4791_routes() | {:proxy, @bob} => proxy_for_xml([], [@carol])})

      assert {:ok, calendars} =
               Discovery.discover_calendars(knowing([alice_calendar()]), skip_breaker: true)

      assert Enum.map(calendars, & &1.owner_name) == [nil, "Carol"]
    end

    test "a calendar the delegator's listed home no longer holds" do
      serve(rfc4791_routes())

      known = [alice_calendar(@alice_home <> "old%20plans/")]
      assert {:ok, calendars} = Discovery.discover_calendars(knowing(known), skip_breaker: true)

      assert Enum.map(calendars, & &1.path) == [
               @bob_home <> "personal/",
               @alice_home <> "personal/",
               @carol_home <> "personal/"
             ]
    end

    test "under a listed home, while another delegator does not answer" do
      serve(%{rfc4791_routes() | {:principal_props, @carol} => 503})

      known = [alice_calendar(@alice_home <> "old/"), carol_calendar()]
      assert {:ok, calendars} = Discovery.discover_calendars(knowing(known), skip_breaker: true)

      assert Enum.map(calendars, & &1.path) == [
               @bob_home <> "personal/",
               @alice_home <> "personal/",
               @carol_home <> "personal/"
             ]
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

  describe "a caller that stops mid-discovery" do
    test "stops the requests still waiting" do
      serve(%{rfc4791_routes() | {:listing, @alice_home} => :no_answer})

      {:ok, caller} =
        Tasks.start(fn -> Discovery.discover_calendars(@client, skip_breaker: true) end)

      assert_receive {:held, request}, 5_000
      held = Process.monitor(request)

      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^held, :process, ^request, _reason}, 5_000
    end
  end

  # The client a rediscovery builds: it carries the integration's stored
  # calendar list.
  defp knowing(known), do: Map.put(@client, :known_calendars, known)

  defp alice_calendar(path \\ @alice_home <> "personal/"),
    do: %CalendarEntry{
      id: path,
      path: path,
      name: "Personal",
      selected: true,
      owner_name: "Alice",
      owner_principal: @alice
    }

  defp carol_calendar do
    path = @carol_home <> "personal/"

    %CalendarEntry{
      id: path,
      path: path,
      name: "Personal",
      selected: true,
      read_only: true,
      owner_name: "Carol",
      owner_principal: @carol
    }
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
        # Held until the process asking is killed, which it reports.
        :no_answer ->
          send(test, {:held, self()})

          receive do
            :never_sent -> conn
          end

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
