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
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Runtime.EventOperations
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  @timezone "Etc/UTC"
  @bob "/remote.php/dav/calendars/bob/personal/"
  @alice "/remote.php/dav/calendars/alice/personal/"
  @carol "/remote.php/dav/calendars/carol/personal/"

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
          hosts: []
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

  defp answer(state, conn, _body), do: {Conn.resp(conn, 207, multistatus(%{})), state}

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
