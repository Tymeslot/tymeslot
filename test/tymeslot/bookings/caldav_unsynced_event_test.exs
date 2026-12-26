defmodule Tymeslot.Bookings.CaldavUnsyncedEventTest do
  @moduledoc """
  A booking whose CalDAV event the host deletes before any sync has read it. A
  sync finds a deleted event through its cached row, so the row is written with
  the event: the booking is cancelled as one deleted later would be.

  The server is simulated over the HTTP client: `CalDAVServer` takes the
  writes, and `CalDAVAccountStub` answers the syncs from what it then holds.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Req.Test, as: ReqTest
  alias Tymeslot.CalDAVServer
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker

  setup do
    TestMocks.setup_email_mocks()
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    CalDAVAccountStub.stub_without_events()
    server = CalDAVServer.start(%{})
    %{user: user} = create_always_bookable_profile()
    %{server: server, user: user}
  end

  # A sync-token delta names what was deleted; a full listing leaves it out.
  for {read, tier} <- [{"a delta", 1}, {"a listing", 3}] do
    describe "an event deleted before the first sync, which reads #{read}" do
      setup ctx, do: book(ctx, unquote(tier))

      test "has its booking cancelled and the guest told", ctx do
        CalDAVServer.remove(ctx.server, ctx.href)
        serve_calendar(ctx, deleted: [ctx.href])

        sync_until_settled(ctx.integration)

        assert_cancelled(ctx.meeting)
        refute ctx.meeting.calendar_uid in cached_uids(ctx.integration)
      end

      test "has its booking cancelled when the event was written anew for a new time", ctx do
        forget_row(ctx)
        CalDAVServer.remove(ctx.server, ctx.href)
        meeting = reschedule(ctx.meeting)
        assert :ok = run(meeting, "update")
        assert [ctx.href] == CalDAVServer.hrefs(ctx.server)

        CalDAVServer.remove(ctx.server, ctx.href)
        serve_calendar(ctx, deleted: [ctx.href])
        sync_until_settled(ctx.integration)

        assert_cancelled(meeting)
      end

      # As those made before the row was written with the event: that nothing is
      # known of the event does not say that it is gone.
      test "keeps a booking whose event was never cached", ctx do
        forget_row(ctx)
        CalDAVServer.remove(ctx.server, ctx.href)
        serve_calendar(ctx, deleted: [ctx.href])

        assert :ok = sync(ctx.integration)
        assert_kept(ctx.meeting, path1())
      end
    end
  end

  describe "the row written with the event" do
    setup ctx, do: book(ctx, 3)

    test "is the one the first sync writes", ctx do
      created = row(ctx)
      serve_calendar(ctx)
      assert :ok = sync(ctx.integration)
      synced = row(ctx)

      assert synced.id == created.id
      assert synced.raw_ical =~ ctx.meeting.calendar_uid

      fields =
        ~w(uid provider provider_calendar_id provider_event_id summary description location
           all_day start_at end_at timezone status transparency role sync_state
           created_by_tymeslot)a

      assert Map.take(created, fields) == Map.take(synced, fields)

      assert_kept(ctx.meeting, path1())
    end

    test "follows an event the server keeps under a name of its own", ctx do
      renamed = "#{path1()}kept%20by%20the-server.ics"
      CalDAVServer.move(ctx.server, ctx.href, renamed)
      serve_calendar(ctx)

      assert :ok = sync(ctx.integration)
      assert_kept(ctx.meeting, path1())
      assert row(ctx).provider_event_id == renamed

      CalDAVServer.remove(ctx.server, renamed)
      serve_calendar(ctx)
      sync_until_settled(ctx.integration)
      assert_cancelled(ctx.meeting)
    end

    test "is dropped when Tymeslot deletes the event", ctx do
      assert {:ok, _cancelled} = Meetings.cancel_meeting(ctx.meeting)
      assert :ok = run(ctx.meeting, "delete")

      assert CalDAVServer.hrefs(ctx.server) == []
      refute ctx.meeting.calendar_uid in cached_uids(ctx.integration)
    end
  end

  # The listing was answered before the event was there, and is held against the
  # cache after its row is.
  test "an event written while a sync is reading the calendar is not taken for deleted", ctx do
    integration = integration(3, integration_attrs(ctx.user))
    meeting = booked(ctx.user, integration)
    ctx = Map.merge(ctx, %{integration: integration, meeting: meeting})
    serve_calendar(ctx, after_listing: fn -> assert :ok = run(meeting, "create") end)

    assert :ok = sync(integration)

    assert [_href] = CalDAVServer.hrefs(ctx.server)
    assert searches() == []
    assert row(ctx).missing_since == nil
    assert_kept(Repo.reload!(meeting), path1())
  end

  # The queued row says what to write, not where the server keeps the event.
  test "an event whose create was queued before it landed is found when deleted", ctx do
    integration = integration(1, integration_attrs(ctx.user))
    meeting = booked(ctx.user, integration)

    assert :ok =
             QueueWiring.tag(meeting, :create, %{
               summary: "Queued",
               start_time: meeting.start_time,
               end_time: meeting.end_time
             })

    assert :ok = run(meeting, "create")
    [href] = CalDAVServer.hrefs(ctx.server)
    ctx = Map.merge(ctx, %{integration: integration, meeting: Repo.reload!(meeting)})
    assert %{provider_event_id: ^href, sync_state: "synced", summary: title} = row(ctx)
    assert title == meeting.title

    CalDAVServer.remove(ctx.server, href)
    serve_calendar(ctx, deleted: [href])
    sync_until_settled(integration)

    assert_cancelled(meeting)
  end

  # A sync that overlapped the create has read more of the event than was sent.
  test "a row a sync has already written is left as it is", ctx do
    integration = integration(3, integration_attrs(ctx.user))
    meeting = booked(ctx.user, integration)
    uid = meeting.calendar_uid

    row =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "caldav",
        uid: uid,
        provider_calendar_id: path1(),
        provider_event_id: "#{path1()}#{uid}.ics",
        raw_ical: "the server's document"
      )

    assert :ok = run(meeting, "create")
    assert Repo.reload!(row).raw_ical == "the server's document"
  end

  defp book(ctx, tier) do
    integration = integration(tier, integration_attrs(ctx.user))
    meeting = booked(ctx.user, integration)

    assert :ok = run(meeting, "create")
    assert [href] = CalDAVServer.hrefs(ctx.server)
    %{integration: integration, meeting: Repo.reload!(meeting), href: href}
  end

  defp integration_attrs(user) do
    [
      user: user,
      base_url: "https://caldav.example.com",
      default_booking_calendar_id: path1()
    ]
  end

  defp booked(user, integration) do
    insert_meeting_for_user(user, %{
      calendar_integration_id: integration.id,
      calendar_path: path1(),
      start_offset: 30 * 86_400
    })
  end

  # The syncs read over the real HTTP client, the search for one event too.
  defp serve_calendar(ctx, opts \\ []) do
    with_scoped_config(:tymeslot, http_client_module: HTTPClient)
    with_scoped_config(:tymeslot, req_test_plug: {ReqTest, :tymeslot_http})

    account = %{
      resources: CalDAVServer.by_collection(ctx.server),
      deltas: %{path1() => %{deleted: Keyword.get(opts, :deleted, [])}}
    }

    case opts[:after_listing] do
      nil -> serve(account)
      write -> serve_then(account(account), write)
    end
  end

  # Runs `write` once, with the writes' own HTTP client, after the calendar was
  # listed.
  defp serve_then(account, write) do
    pending = start_supervised!({Agent, fn -> true end})
    calendar = path1()

    ReqTest.stub(:tymeslot_http, fn conn ->
      answered = CalDAVAccountStub.serve(conn, account)

      if conn.method == "REPORT" and conn.request_path == calendar and
           Agent.get_and_update(pending, &{&1, false}) do
        with_scoped_config(:tymeslot, http_client_module: Tymeslot.HTTPClientMock)
        write.()
        with_scoped_config(:tymeslot, http_client_module: HTTPClient)
      end

      answered
    end)
  end

  defp row(ctx) do
    {:ok, row} =
      ProviderCalendarEventQueries.get_by_uid(ctx.integration.id, ctx.meeting.calendar_uid)

    row
  end

  defp forget_row(ctx),
    do: ProviderCalendarEventQueries.delete_by_uid(ctx.integration.id, ctx.meeting.calendar_uid)

  defp reschedule(meeting) do
    meeting
    |> Changeset.change(
      start_time: DateTime.add(meeting.start_time, 3600, :second),
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()
  end

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
