defmodule Tymeslot.Integrations.Calendar.CalDAV.EventListingTest do
  @moduledoc """
  A server that answers a calendar-query with resources but not their calendar
  data: those events are then read by href with calendar-multiget, and a
  calendar that still cannot be read is an error, never an empty one.
  """

  use Tymeslot.HttpTransportCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.CalDAVSyncTestFixtures, only: [caldav_report_xml: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalDAV.EventListing
  alias Tymeslot.Integrations.Calendar.CalDAV.Events

  @path "/calendars/user/personal/"
  @client %{
    base_url: "https://caldav.example.com",
    username: "user",
    password: "pass",
    calendar_paths: [@path],
    provider: :caldav
  }

  defp href(name), do: "#{@path}#{name}.ics"

  defp ical(uid) do
    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:#{uid}
    DTSTART:20300601T100000Z
    DTEND:20300601T110000Z
    SUMMARY:Event #{uid}
    END:VEVENT
    END:VCALENDAR
    """
  end

  # Answers the calendar-query with `listing`, and each calendar-multiget with
  # `multiget`, given the hrefs asked for. Every multiget is reported to the test.
  defp serve(listing, multiget) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      if body =~ "calendar-multiget" do
        hrefs =
          List.flatten(Regex.scan(~r{<d:href>(.*?)</d:href>}, body, capture: :all_but_first))

        send(test_pid, {:multiget, conn.request_path, Conn.get_req_header(conn, "depth"), hrefs})
        multiget.(conn, hrefs)
      else
        multistatus(conn, listing)
      end
    end)
  end

  defp multistatus(conn, entries) do
    conn
    |> Conn.put_resp_header("content-type", "application/xml")
    |> Conn.send_resp(207, caldav_report_xml(entries))
  end

  # A server that gives the data when asked by href, except for `bad` hrefs.
  defp with_data(bad \\ []) do
    fn conn, hrefs ->
      multistatus(
        conn,
        Enum.map(hrefs, &{&1, if(&1 in bad, do: "", else: ical(Path.basename(&1, ".ics")))})
      )
    end
  end

  defp fetch do
    with {:ok, %{events: events}} <- fetch_listing(), do: {:ok, events}
  end

  defp fetch_listing do
    Events.fetch_listing(
      @client,
      @path,
      ~U[2030-01-01 00:00:00Z],
      ~U[2030-12-31 00:00:00Z],
      skip_breaker: true,
      retry_opts: [max_attempts: 1]
    )
  end

  test "events listed without data are read by href" do
    serve([{href("a"), ""}, {href("b%40c&amp;d"), ""}], with_data())

    assert {:ok, [first, second]} = fetch()
    assert %{uid: "a", summary: "Event a", etag: "test-etag"} = first
    assert first.href == href("a")
    assert second.href == href("b%40c&d")

    # Sent to the calendar itself, each href as the server spelled it.
    assert_received {:multiget, @path, [], [first_href, second_href]}
    assert {first_href, second_href} == {href("a"), href("b%40c&amp;d")}
  end

  test "a long listing is read in batches, and one bad event does not lose the rest" do
    hrefs = Enum.map(1..101, &href("event-#{&1}"))
    last = List.last(hrefs)
    serve(Enum.map(hrefs, &{&1, ""}), with_data([last]))

    assert {:ok, %{events: events, unreadable_hrefs: [^last]}} = fetch_listing()
    assert Enum.map(events, & &1.href) == hrefs -- [last]

    assert_received {:multiget, _path, _depth, first_batch}
    assert_received {:multiget, _path, _depth, [^last]}
    assert length(first_batch) == 100
  end

  test "names the resources it could not read, listed or read by href" do
    serve([{href("a"), ical("a")}, {href("bad"), "not iCalendar"}], with_data())
    assert {:ok, %{events: [%{uid: "a"}], unreadable_hrefs: unreadable}} = fetch_listing()
    assert unreadable == [href("bad")]

    # One garbled in the answer by href, and one that answer leaves out.
    serve(Enum.map(~w(a bad missing), &{href(&1), ""}), fn conn, hrefs ->
      with_data([href("bad")]).(conn, hrefs -- [href("missing")])
    end)

    assert {:ok, %{events: [%{uid: "a"}], unreadable_hrefs: unreadable}} = fetch_listing()
    assert unreadable == [href("bad"), href("missing")]
  end

  test "a client of no stored integration has no last known times to add" do
    serve([{href("a"), ical("a")}, {href("bad"), "not iCalendar"}], with_data())

    assert {:ok, [%{uid: "a"}]} =
             Events.fetch_events(
               @client,
               @path,
               ~U[2030-01-01 00:00:00Z],
               ~U[2030-12-31 00:00:00Z],
               skip_breaker: true,
               retry_opts: [max_attempts: 1]
             )
  end

  describe "a server that lists the calendar itself among its events" do
    test "is read as an empty calendar when it lists nothing else" do
      # A server may spell its own path otherwise than the stored one.
      for itself <- [@path, "/calendars/user/personal", "/calendars/us%65r/personal/"] do
        serve([{itself, ""}], with_data())

        assert {itself, fetch()} == {itself, {:ok, []}}
        assert Events.find_calendar_event(@client, @path, "a") == {:error, :not_found}
      end

      refute_received {:multiget, _path, _depth, _hrefs}
    end

    test "is asked for its events only" do
      serve([{@path, ""}, {href("a"), ""}], with_data())

      assert {:ok, [%{uid: "a"}]} = fetch()
      assert_received {:multiget, _path, _depth, hrefs}
      assert hrefs == [href("a")]
    end

    test "is still unreadable when an event beside it is" do
      serve([{@path, ""}, {href("a"), "not a calendar"}], with_data())

      assert fetch() == {:error, :unreadable_calendar_data}
    end
  end

  test "a listing with all its data, or with something else as data, asks nothing more" do
    serve([{href("a"), ical("a")}, {href("b"), "not a calendar"}], with_data())
    assert {:ok, [%{uid: "a"}]} = fetch()

    serve([{href("a"), "not a calendar"}], with_data())
    assert fetch() == {:error, :unreadable_calendar_data}

    refute_received {:multiget, _path, _depth, _hrefs}
  end

  describe "a listing that leaves out the data of some events only" do
    setup do
      %{
        listing: [
          {href("a"), ical("a")},
          {href("withheld"), ""},
          {href("garbled"), "not a calendar"}
        ]
      }
    end

    test "has those read by href, and no others", %{listing: listing} do
      serve(listing, with_data())

      assert {:ok, %{events: events, unreadable_hrefs: unreadable}} = fetch_listing()
      assert Enum.map(events, & &1.uid) == ["a", "withheld"]
      assert unreadable == [href("garbled")]

      assert_received {:multiget, @path, [], hrefs}
      assert hrefs == [href("withheld")]
    end

    test "keeps what it could read when the rest cannot be had", %{listing: listing} do
      answers = [
        with_data([href("withheld")]),
        fn conn, _hrefs -> Conn.send_resp(conn, 403, "") end,
        fn conn, _hrefs -> ReqTest.transport_error(conn, :timeout) end
      ]

      for answer <- answers do
        serve(listing, answer)

        assert {:ok, %{events: [%{uid: "a"}], unreadable_hrefs: unreadable}} = fetch_listing()
        assert Enum.sort(unreadable) == [href("garbled"), href("withheld")]
        assert_received {:multiget, _path, _depth, _hrefs}
      end
    end
  end

  describe "a server that does not give the data by href either" do
    test "is an unreadable calendar, not an empty one" do
      withheld = fn conn, hrefs -> multistatus(conn, Enum.map(hrefs, &{&1, ""})) end
      nothing = fn conn, _hrefs -> multistatus(conn, []) end

      for answer <- [withheld, nothing] do
        serve([{href("a"), ""}], answer)
        assert fetch() == {:error, :unreadable_calendar_data}
        assert_received {:multiget, _path, _depth, _hrefs}
      end
    end

    # Under their own names, a 404 would deselect the calendar, a 401 or 403
    # ask for new credentials and a 500 count against the server's breaker.
    test "is an unreadable calendar whatever status refuses the request" do
      for status <- [400, 401, 403, 404, 500, 501] do
        serve([{href("a"), ""}], fn conn, _hrefs -> Conn.send_resp(conn, status, "") end)

        assert {status, fetch()} == {status, {:error, :unreadable_calendar_data}}
        assert_received {:multiget, _path, _depth, _hrefs}
      end
    end
  end

  test "a request that times out fails the read, whatever was read before it" do
    listing = Enum.map(1..101, &{href("event-#{&1}"), ""})

    serve(listing, fn conn, hrefs ->
      if length(hrefs) == 100,
        do: with_data().(conn, hrefs),
        else: ReqTest.transport_error(conn, :timeout)
    end)

    assert fetch() == {:error, :timeout}
  end

  test "a read past its deadline sends no further request" do
    serve([], with_data())
    body = caldav_report_xml([{href("a"), ""}])

    assert EventListing.read(@client, @path, body, System.monotonic_time(:millisecond) - 1) ==
             {:error, :timeout}

    refute_received {:multiget, _path, _depth, _hrefs}
  end

  test "an event looked up by its UID is not absent while one listed cannot be read" do
    serve([{href("a"), ""}, {href("bad"), ""}], with_data([href("bad")]))

    assert {:ok, [%{uid: "a"}]} = Events.find_calendar_event(@client, @path, "a")

    assert Events.find_calendar_event(@client, @path, "b") ==
             {:error, :unreadable_calendar_data}
  end

  test "an event looked up by its UID is read by href too" do
    serve([{href("a"), ""}], with_data())

    assert {:ok, [%{uid: "a"}]} = Events.find_calendar_event(@client, @path, "a")
  end
end
