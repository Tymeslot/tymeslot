defmodule Tymeslot.Bookings.CaldavDelegatedCalendarJourneyTest do
  @moduledoc """
  A booking made into a calendar another person has delegated to the host's
  CalDAV login (Nextcloud), from the offer to the cancellation.

  Discovery lists the delegator's calendars beside the login's own, on the
  integration's own origin, so a selected one is an ordinary writable entry
  of `calendar_list`: the write guard (`writable_calendar_paths`) is not
  loosened for it, and a read-only delegated calendar is refused by the same
  guard. Every stubbed URL stays on the integration's origin, since event
  URLs resolve against it.

  The server is simulated over the HTTP transport (`Req.Test`), with the real
  CalDAV provider and runtime in front of it, so each request path shows which
  collection was addressed.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.CalDAVTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Runtime.EventOperations
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!
  setup :capture_scoped_admin_alerts

  @timezone "Etc/UTC"
  @bob "/remote.php/dav/calendars/bob/personal/"
  @alice "/remote.php/dav/calendars/alice/personal/"
  @carol "/remote.php/dav/calendars/carol/personal/"

  @bob_principal "/remote.php/dav/principals/users/bob/"
  @alice_principal "/remote.php/dav/principals/users/alice/"
  @carol_principal "/remote.php/dav/principals/users/carol/"
  @bob_home "/remote.php/dav/calendars/bob/"
  @alice_home "/remote.php/dav/calendars/alice/"
  @carol_home "/remote.php/dav/calendars/carol/"

  setup do
    TestMocks.setup_email_mocks()

    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    # The suite points `:calendar_module` at a Mox double; this journey is
    # about what reaches the server, so the production implementation runs.
    with_scoped_config(
      :tymeslot,
      :calendar_module,
      Tymeslot.Integrations.Calendar.Runtime.Operations
    )

    %{user: user, profile: profile} = create_always_bookable_profile(timezone: @timezone)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "nextcloud",
        base_url: "https://cloud.example.com/remote.php/dav",
        username_encrypted: Encryption.encrypt("bob"),
        calendar_paths: [@bob, @alice, @carol],
        default_booking_calendar_id: @bob,
        calendar_list: [
          %{id: @bob, path: @bob, name: "Personal", selected: true, primary: true},
          %{
            id: @alice,
            path: @alice,
            name: "Personal",
            selected: true,
            owner_name: "Alice",
            blocks_availability: true
          },
          %{
            id: @carol,
            path: @carol,
            name: "Personal",
            selected: true,
            read_only: true,
            owner_name: "Carol"
          }
        ]
      )

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Consultation",
        duration_minutes: 30,
        calendar_integration_id: integration.id,
        target_calendar_id: @alice
      )

    date = Date.add(Date.utc_today(), 5)

    server =
      start_server(%{@alice => [busy_resource(date, "alice-busy", ~T[10:00:00], ~T[10:30:00])]})

    %{
      user: user,
      profile: profile,
      integration: integration,
      meeting_type: meeting_type,
      date: date,
      server: server
    }
  end

  test "a booking is written into the delegator's calendar", ctx do
    offered = slots(ctx)
    assert "2:00 PM" in offered
    refute "10:00 AM" in offered
    assert Enum.any?(requests(ctx.server), &match?({"REPORT", @alice}, &1))

    meeting = book(ctx, "14:00")
    assert meeting.calendar_path == @alice
    assert %{success: 1, failure: 0} = drain_calendar_jobs()

    assert {"PUT", put_path} = last_write(ctx.server)
    assert String.starts_with?(put_path, @alice)
    assert String.ends_with?(put_path, ".ics")
    assert Repo.get!(MeetingSchema, meeting.id).calendar_path == @alice
    assert Enum.reject(writes(ctx.server), fn {_m, path} -> path =~ @alice end) == []
    assert_origin(ctx.server)
  end

  test "rescheduling and cancelling address the delegator's calendar", ctx do
    meeting = book(ctx, "14:00")
    assert %{success: 1, failure: 0} = drain_calendar_jobs()
    {"PUT", event_url} = last_write(ctx.server)

    assert {:ok, _moved} =
             Reschedule.execute(
               meeting.uid,
               %{
                 date: Date.to_iso8601(ctx.date),
                 time: "3:00 PM",
                 duration: "30min",
                 user_timezone: @timezone
               },
               ctx.user.id
             )

    assert %{failure: 0} = drain_calendar_jobs()
    assert {"PUT", ^event_url} = last_write(ctx.server)

    assert {:ok, _cancelled} = Cancel.execute(Repo.get!(MeetingSchema, meeting.id))
    assert %{failure: 0} = drain_calendar_jobs()
    assert {"DELETE", ^event_url} = last_write(ctx.server)

    # Two PUTs (create, move) and the DELETE, all on Alice's event; nothing
    # reached Bob's or Carol's collection.
    assert ["DELETE", "PUT", "PUT"] =
             ctx.server |> writes() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    assert Enum.reject(writes(ctx.server), fn {_m, path} -> path == event_url end) == []
    assert_origin(ctx.server)
  end

  test "a read-only delegated calendar is never the destination", ctx do
    assert [@bob, @alice] =
             ctx.integration.calendar_list
             |> Calendar.writable_calendars()
             |> Enum.map(& &1.path)

    # The same create names Alice's calendar and is honoured, so the refusal
    # of Carol's is the guard's, not a request the grid never reaches.
    assert {:ok, _created} = create_event(ctx, @alice)
    assert {"PUT", @alice <> "grid-event-1.ics"} = last_write(ctx.server)

    assert {:ok, _created} = create_event(ctx, @carol, "grid-event-2")
    assert {"PUT", @bob <> "grid-event-2.ics"} = last_write(ctx.server)
    refute Enum.any?(requests(ctx.server), fn {_m, path} -> path =~ "/carol/" end)
    assert_origin(ctx.server)
  end

  test "the write guard still refuses a foreign path", ctx do
    foreign = "/remote.php/dav/calendars/mallory/personal/"

    assert {:ok, _created} = create_event(ctx, foreign)

    assert {"PUT", @bob <> "grid-event-1.ics"} = last_write(ctx.server)
    refute Enum.any?(requests(ctx.server), fn {_m, path} -> path =~ "/mallory/" end)
  end

  describe "a delegated calendar reached through discovery" do
    # Connected with only Bob's own calendar; Alice's arrives by discovery.
    setup %{integration: integration, server: server} do
      Agent.update(server, &%{&1 | dav: discovery_routes()})

      integration =
        integration
        |> Changeset.change(
          calendar_paths: [@bob],
          calendar_list: [
            %{id: @bob, path: @bob, name: "Personal", selected: true, primary: true}
          ]
        )
        |> Repo.update!()

      %{integration: integration}
    end

    test "is listed by a refresh, chosen, and takes the booking", ctx do
      listed = refresh(ctx)

      assert %{owner_name: "Alice", selected: false} = Enum.find(listed, &(&1.path == @alice))
      assert %{owner_name: "Carol", read_only: true} = Enum.find(listed, &(&1.path == @carol))

      assert {:ok, _updated} =
               Calendar.set_calendar_state(ctx.user.id, ctx.integration.id, @alice, :block)

      refute "10:00 AM" in slots(ctx)

      meeting = book(ctx, "14:00")
      assert meeting.calendar_path == @alice
      assert %{success: 1, failure: 0} = drain_calendar_jobs()

      assert {"PUT", put_path} = last_write(ctx.server)
      assert String.starts_with?(put_path, @alice)
      assert_origin(ctx.server)
    end

    test "stays chosen and blocking while its owner's server does not answer", ctx do
      refresh(ctx)

      {:ok, _updated} =
        Calendar.set_calendar_state(ctx.user.id, ctx.integration.id, @alice, :block)

      for unanswered <- [
            {:listing, @alice_home},
            {:principal_props, @alice_principal},
            {:proxy, @bob_principal}
          ] do
        route(ctx.server, unanswered, 503)

        assert %{selected: true, blocks_availability: true} =
                 Enum.find(refresh(ctx), &(&1.path == @alice))

        assert alice_in_use?(ctx)
        assert removed(ctx) == []
        assert emailed() == []
        refute "10:00 AM" in slots(ctx)

        route(ctx.server, unanswered, discovery_routes()[unanswered])
      end
    end

    test "is removed once the delegation is withdrawn", ctx do
      refresh(ctx)

      {:ok, _updated} =
        Calendar.set_calendar_state(ctx.user.id, ctx.integration.id, @alice, :block)

      route(ctx.server, {:proxy, @bob_principal}, proxy_for_xml([], [@carol_principal]))

      refute Enum.any?(refresh(ctx), &(&1.path == @alice))
      refute alice_in_use?(ctx)
      assert removed(ctx) == [@alice]
      assert emailed() == [["Personal"]]
      assert "10:00 AM" in slots(ctx)
    end

    # The event stays in Alice's calendar, which Bob can no longer reach, so
    # the move is reported to him rather than written to his own calendar
    # under the same name, or counted as done.
    test "a booking moved after its calendar left the list is reported to the host", ctx do
      {meeting, event_url} = book_then_withdraw(ctx)

      assert {:ok, _moved} =
               Reschedule.execute(
                 meeting.uid,
                 %{
                   date: Date.to_iso8601(ctx.date),
                   time: "3:00 PM",
                   duration: "30min",
                   user_timezone: @timezone
                 },
                 ctx.user.id
               )

      assert %{discard: 1, failure: 0, success: 0} = drain_calendar_jobs()
      assert_left_alone(ctx, meeting, event_url)
    end

    test "a booking whose calendar left the list before its event was written is reported",
         ctx do
      refresh(ctx)

      {:ok, _updated} =
        Calendar.set_calendar_state(ctx.user.id, ctx.integration.id, @alice, :block)

      meeting = book(ctx, "14:00")
      withdraw_alice(ctx)

      assert %{discard: 1, failure: 0, success: 0} = drain_calendar_jobs()
      assert writes(ctx.server) == []
      assert_host_told(meeting)
    end

    test "a booking cancelled after its calendar left the list is reported to the host", ctx do
      {meeting, event_url} = book_then_withdraw(ctx)

      assert {:ok, _cancelled} = Cancel.execute(Repo.get!(MeetingSchema, meeting.id))

      assert %{discard: 1, failure: 0, success: 0} = drain_calendar_jobs()
      assert_left_alone(ctx, meeting, event_url)
    end
  end

  # Books into Alice's delegated calendar, then has Alice withdraw the
  # delegation and a refresh drop her calendar from the list.
  defp book_then_withdraw(ctx) do
    refresh(ctx)

    {:ok, _updated} =
      Calendar.set_calendar_state(ctx.user.id, ctx.integration.id, @alice, :block)

    meeting = book(ctx, "14:00")
    assert %{success: 1, failure: 0} = drain_calendar_jobs()
    {"PUT", event_url} = last_write(ctx.server)
    assert String.starts_with?(event_url, @alice)

    withdraw_alice(ctx)
    assert Repo.get!(MeetingSchema, meeting.id).calendar_path == @alice

    {meeting, event_url}
  end

  defp withdraw_alice(ctx) do
    route(ctx.server, {:proxy, @bob_principal}, proxy_for_xml([], [@carol_principal]))
    refute Enum.any?(refresh(ctx), &(&1.path == @alice))
  end

  # The create was the only write; the event is still where it was booked;
  # the host is told about it.
  defp assert_left_alone(ctx, meeting, event_url) do
    assert writes(ctx.server) == [{"PUT", event_url}]
    assert ctx.server |> Agent.get(& &1.resources) |> get_in([@alice, event_url])
    assert_host_told(meeting)
  end

  # Emailed, since only the host can act on it; no operator alert, since no
  # operator can.
  defp assert_host_told(meeting) do
    refute_received {:send_alert, :calendar_sync_error, _payload}

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_calendar_sync_error",
        "meeting_id" => meeting.id,
        "error_reason" => "booking_calendar_unavailable"
      }
    )
  end

  # The refresh opening the meeting type form starts.
  defp refresh(%{integration: integration, user: user}) do
    {:ok, _pid} = Calendar.refresh_calendar_list_async(integration.id, user.id, "meeting-form")
    id = integration.id
    assert_receive {:calendar_list_refreshed, "meeting-form", ^id, listed}, 5_000
    listed
  end

  defp alice_in_use?(%{integration: integration}) do
    CalendarIntegrationSchema
    |> Repo.get!(integration.id)
    |> Map.fetch!(:calendar_list)
    |> Enum.any?(&(&1.path == @alice and &1.selected and &1.blocks_availability))
  end

  defp removed(%{integration: integration}) do
    CalendarIntegrationSchema
    |> Repo.get!(integration.id)
    |> Map.fetch!(:removed_calendars)
    |> Enum.map(& &1.id)
  end

  defp emailed, do: Enum.map(all_enqueued(worker: EmailWorker), & &1.args["calendar_names"])

  defp route(server, key, answer),
    do: Agent.update(server, &%{&1 | dav: Map.put(&1.dav, key, answer)})

  # Bob's own account (guessed path, then his principal for the proxy step),
  # Alice delegating for writing and Carol for reading.
  defp discovery_routes do
    %{
      {:listing, @bob_home} =>
        calendar_listing_xml(@bob_home, [{@bob, "Personal", ["read", "write"]}]),
      {:principal, "/remote.php/dav/"} => principal_xml(@bob_principal),
      {:proxy, @bob_principal} => proxy_for_xml([@alice_principal], [@carol_principal]),
      {:principal_props, @alice_principal} =>
        delegator_principal_xml(@alice_principal, "Alice", @alice_home, "alice@example.com"),
      {:listing, @alice_home} =>
        calendar_listing_xml(@alice_home, [{@alice, "Personal", ["read", "write"]}]),
      {:principal_props, @carol_principal} =>
        delegator_principal_xml(@carol_principal, "Carol", @carol_home, nil),
      {:listing, @carol_home} =>
        calendar_listing_xml(@carol_home, [{@carol, "Personal", ["read", "write"]}])
    }
  end

  # A create the way the calendar grid makes one: it names the calendar it
  # wants, and the client's guard decides whether that is honoured.
  defp create_event(ctx, calendar_id, uid \\ "grid-event-1") do
    EventOperations.create_event(
      %{
        uid: uid,
        summary: "Planning",
        start_time: DateTime.new!(ctx.date, ~T[16:00:00], @timezone),
        end_time: DateTime.new!(ctx.date, ~T[16:30:00], @timezone),
        calendar_id: calendar_id
      },
      {ctx.integration.id, ctx.user.id}
    )
  end

  defp slots(%{profile: profile, meeting_type: meeting_type, date: date}) do
    AvailabilityCache.invalidate_for_user(profile.user_id)

    {:ok, slots} =
      Offer.slots_for_date(
        %{profile: profile, user_timezone: @timezone, meeting_type: meeting_type},
        Date.to_iso8601(date),
        30
      )

    Enum.map(slots, fn
      %{time: time} -> time
      time -> time
    end)
  end

  defp book(ctx, time) do
    assert {:ok, meeting} = submit(ctx, time)
    meeting
  end

  defp submit(%{user: user, meeting_type: meeting_type, profile: profile, date: date}, time) do
    AvailabilityCache.invalidate_for_user(profile.user_id)

    Orchestrator.submit_booking(
      %{
        form_data: %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""},
        meeting_params: %{
          date: date,
          time: time,
          duration: "30min",
          user_timezone: @timezone,
          organizer_user_id: user.id,
          meeting_type_id: meeting_type.id
        }
      },
      organizer_user_id: user.id
    )
  end

  defp drain_calendar_jobs, do: Oban.drain_queue(queue: :calendar_events)

  # A CalDAV server holding `resources` (`%{collection => [{href, ical}]}`):
  # a PUT stores its body under the request path, a REPORT lists what a
  # collection holds, a DELETE removes. Every request is recorded in order as
  # `{method, path}`.
  defp start_server(resources) do
    {:ok, server} =
      Agent.start_link(fn ->
        %{
          resources: Map.new(resources, fn {k, v} -> {k, Map.new(v)} end),
          requests: [],
          hosts: [],
          # Discovery's PROPFINDs, by `{kind, path}` (`propfind_kind/1`);
          # every other PROPFIND draws an empty multistatus.
          dav: %{}
        }
      end)

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      Agent.get_and_update(server, fn state ->
        state = %{
          state
          | requests: state.requests ++ [{conn.method, conn.request_path}],
            hosts: [conn.host | state.hosts]
        }

        answer(state, conn, body)
      end)
    end)

    server
  end

  defp answer(state, %{method: "PUT"} = conn, body) do
    collection = collection_of(conn.request_path)

    resources =
      Map.update(
        state.resources,
        collection,
        %{conn.request_path => body},
        &Map.put(&1, conn.request_path, body)
      )

    {conn |> Conn.put_resp_header("etag", ~s("etag-1")) |> Conn.resp(201, ""),
     %{state | resources: resources}}
  end

  defp answer(state, %{method: "REPORT"} = conn, _body) do
    items = Map.get(state.resources, conn.request_path, %{})

    {conn |> Conn.put_resp_content_type("application/xml") |> Conn.resp(207, multistatus(items)),
     state}
  end

  defp answer(state, %{method: "DELETE"} = conn, _body) do
    collection = collection_of(conn.request_path)
    resources = Map.update(state.resources, collection, %{}, &Map.delete(&1, conn.request_path))
    {Conn.resp(conn, 204, ""), %{state | resources: resources}}
  end

  defp answer(state, %{method: method} = conn, _body) when method in ["HEAD", "GET"] do
    case get_in(state.resources, [collection_of(conn.request_path), conn.request_path]) do
      nil -> {Conn.resp(conn, 404, ""), state}
      body -> {conn |> Conn.put_resp_header("etag", ~s("etag-1")) |> Conn.resp(200, body), state}
    end
  end

  defp answer(state, %{method: "PROPFIND"} = conn, body) do
    case Map.get(state.dav, {propfind_kind(body), conn.request_path}) do
      nil ->
        {Conn.resp(conn, 207, multistatus(%{})), state}

      status when is_integer(status) ->
        {Conn.resp(conn, status, ""), state}

      xml ->
        {conn |> Conn.put_resp_content_type("application/xml") |> Conn.resp(207, xml), state}
    end
  end

  defp answer(state, conn, _body), do: {Conn.resp(conn, 207, multistatus(%{})), state}

  defp propfind_kind(body) do
    cond do
      body =~ "current-user-principal" -> :principal
      body =~ "calendar-proxy-write-for" -> :proxy
      body =~ "calendar-home-set" -> :principal_props
      true -> :listing
    end
  end

  defp multistatus(items) do
    responses =
      Enum.map_join(items, fn {href, ical} ->
        """
        <D:response>
          <D:href>#{href}</D:href>
          <D:propstat>
            <D:prop>
              <D:getetag>"etag-1"</D:getetag>
              <C:calendar-data><![CDATA[#{ical}]]></C:calendar-data>
            </D:prop>
            <D:status>HTTP/1.1 200 OK</D:status>
          </D:propstat>
        </D:response>
        """
      end)

    ~s(<D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">#{responses}</D:multistatus>)
  end

  defp busy_resource(date, uid, from, to) do
    stamp = fn time ->
      Elixir.Calendar.strftime(DateTime.new!(date, time, "Etc/UTC"), "%Y%m%dT%H%M%SZ")
    end

    {@alice <> uid <> ".ics",
     """
     BEGIN:VCALENDAR
     VERSION:2.0
     PRODID:-//Test//EN
     BEGIN:VEVENT
     UID:#{uid}
     DTSTAMP:#{stamp.(~T[00:00:00])}
     DTSTART:#{stamp.(from)}
     DTEND:#{stamp.(to)}
     SUMMARY:Alice: dentist
     END:VEVENT
     END:VCALENDAR
     """}
  end

  defp collection_of(path), do: path |> Path.dirname() |> Kernel.<>("/")

  # Event URLs resolve against the integration's origin, so a request that
  # strayed to another host would make the paths asserted above meaningless.
  defp assert_origin(server) do
    hosts = Agent.get(server, & &1.hosts)
    assert hosts != []
    assert Enum.uniq(hosts) == ["cloud.example.com"]
  end

  defp requests(server), do: Agent.get(server, & &1.requests)

  defp writes(server),
    do:
      server
      |> requests()
      |> Enum.reject(fn {method, _path} -> method in ["REPORT", "PROPFIND", "HEAD", "GET"] end)

  defp last_write(server), do: server |> writes() |> List.last()
end
