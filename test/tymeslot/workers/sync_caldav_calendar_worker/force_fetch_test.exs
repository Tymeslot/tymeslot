defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.ForceFetchTest do
  @moduledoc """
  Covers the worker's `force_full_fetch` mode: bypasses Tier 1 delta sync,
  issues a calendar-query REPORT against every path, resets sync state on
  success, and preserves it on failure.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  describe "perform/1 - force_full_fetch mode" do
    test "runs full fetch on every calendar path, bypassing Tier 1 delta sync" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1(), path2()],
          caldav_sync_tokens: %{path1() => "old-token-a", path2() => "old-token-b"}
        )

      # Both paths MUST receive a calendar-query REPORT (not a sync-collection).
      # sync-collection bodies contain `<d:sync-collection>`; calendar-query contains
      # `<c:calendar-query>`. We assert the delta path is never hit by rejecting any
      # body that contains sync-collection.
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:body, conn.request_path, body})
        respond_to_dual_paths(conn)
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "force_full_fetch" => true
               })

      path_a = path1()
      path_b = path2()

      assert_receive {:body, ^path_a, path1_body}
      assert_receive {:body, ^path_b, path2_body}
      refute path1_body =~ "sync-collection"
      refute path2_body =~ "sync-collection"
      assert path1_body =~ "calendar-query"
      assert path2_body =~ "calendar-query"

      cached_uids =
        Repo.all(
          from e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id,
            select: e.uid
        )

      assert "event-from-path1@test" in cached_uids
      assert "event-from-path2@test" in cached_uids

      # Integration state: every path's sync token cleared, last_full_sync_at set,
      # and the detected tier is reset to nil so the next normal sync
      # re-probes the server's capabilities (handles e.g. a server
      # upgrade that enabled sync-collection support).
      reloaded = Repo.reload!(integration)
      assert reloaded.caldav_sync_tokens == %{}
      assert is_nil(reloaded.caldav_sync_tier)
      assert %DateTime{} = reloaded.last_full_sync_at
      assert %DateTime{} = reloaded.last_external_sync_at
    end

    # The sync used to read no VALARMs, so a row cached before it did says
    # `reminders: []`, and a delta sync never sends an event that has not
    # changed. The daily forced full fetch (`FallbackSyncSweepWorker`) is what
    # gives such a row its reminders: it rewrites every row it reads.
    test "gives a row cached before alarms were read the reminders its alarms make" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1()],
          caldav_sync_tokens: %{path1() => "old-token"}
        )

      ical = """
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Test//Test//EN
      BEGIN:VEVENT
      UID:with-alarm@test
      DTSTART:20261215T100000Z
      DTEND:20261215T110000Z
      SUMMARY:Review
      BEGIN:VALARM
      ACTION:DISPLAY
      TRIGGER:-PT30M
      DESCRIPTION:Reminder
      END:VALARM
      END:VEVENT
      END:VCALENDAR
      """

      row =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          provider: "caldav",
          provider_calendar_id: path1(),
          provider_event_id: "#{path1()}with-alarm.ics",
          uid: "with-alarm@test",
          summary: "Review",
          start_at: ~U[2026-12-15 10:00:00.000000Z],
          end_at: ~U[2026-12-15 11:00:00.000000Z],
          all_day: false,
          reminders: [],
          etag: "\"test-etag\"",
          raw_ical: ical,
          sync_state: "synced"
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, caldav_report_xml("#{path1()}with-alarm.ics", ical))
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "force_full_fetch" => true
               })

      assert [%{"method" => "popup", "minutes_before" => 30}] = Repo.reload!(row).reminders
    end

    test "on fetch failure, leaves sync token and last_full_sync_at unchanged" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1()],
          caldav_sync_tokens: %{path1() => "preserved-token"},
          last_full_sync_at: ~U[2026-01-01 00:00:00Z]
        )

      # Capture the request body so we can prove the forced full-fetch path
      # (calendar-query REPORT) was taken and not the Tier 1 delta path
      # (sync-collection REPORT). A raw transport error is the simplest way
      # to reach the {:error, reason} branch of sync_forced_full_fetch/2.
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:body, body})
        ReqTest.transport_error(conn, :econnrefused)
      end)

      result =
        perform_job(SyncCalDavCalendarWorker, %{
          "calendar_integration_id" => integration.id,
          "force_full_fetch" => true
        })

      assert_receive {:body, body}
      assert body =~ "calendar-query"
      refute body =~ "sync-collection"

      # Discarded rather than retried: a refused connection is the remote being
      # away, which the three attempts within the minute cannot mend. What this
      # test is about is what the failed cycle leaves behind, either way.
      assert {:discard, _reason} = result

      reloaded = Repo.reload!(integration)
      assert reloaded.caldav_sync_tokens == %{path1() => "preserved-token"}
      assert reloaded.last_full_sync_at == ~U[2026-01-01 00:00:00Z]
    end

    for failure <- [:too_large, :unreadable] do
      test "with one calendar #{failure}, later syncs read the others by their changes" do
        integration =
          insert(:calendar_integration,
            provider: "caldav",
            is_active: true,
            caldav_sync_tier: 1,
            calendar_paths: [path1(), path2()],
            caldav_sync_tokens: %{path1() => "old-token-a", path2() => "old-token-b"}
          )

        stub_path1_failing(unquote(failure))

        assert {:discard, _reason} = sync(integration, %{"force_full_fetch" => true})
        assert reads() == [{path1(), :full}, {path2(), :full}]

        reloaded = Repo.reload!(integration)
        refute SyncSchedule.full_fetch_due?(reloaded, DateTime.utc_now())
        assert reloaded.caldav_sync_tokens == %{}

        # Each calendar starts over from a token read now; the one that fails
        # does not earn it.
        assert {:discard, _reason} = sync(integration)
        assert reads() == [{path1(), :full}, {path2(), :full}]
        assert Repo.reload!(integration).caldav_sync_tokens == %{path2() => "token-1"}

        assert {:discard, _reason} = sync(integration)
        assert reads() == [{path1(), :full}, {path2(), :delta}]
        assert Repo.reload!(integration).caldav_sync_tokens == %{path2() => "token-2"}
      end
    end

    test "flags for reconnection instead of reporting success when calendar_paths is empty" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          calendar_paths: []
        )

      assert {:discard, _reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "force_full_fetch" => true
               })

      reloaded = Repo.reload!(integration)
      assert is_nil(reloaded.last_full_sync_at)
      assert is_nil(reloaded.last_external_sync_at)

      # Without the flag the fallback sweep re-enqueues this same no-op every
      # cycle, because the timestamps it keys off never advance.
      assert reloaded.needs_reauth
      assert reloaded.sync_error =~ "No calendar is selected"
    end

    test "skips tier detection when forced, even if caldav_sync_tier is nil" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: nil,
          calendar_paths: [path1()]
        )

      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, _body, conn} = Conn.read_body(conn)
        send(test_pid, {:method, conn.method, conn.request_path})

        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "force_full_fetch" => true
               })

      # No PROPFIND (tier detection probe) should have fired.
      refute_received {:method, "PROPFIND", _path}

      reloaded = Repo.reload!(integration)
      assert is_nil(reloaded.caldav_sync_tier)
      assert %DateTime{} = reloaded.last_full_sync_at
    end
  end

  defp sync(integration, args \\ %{}) do
    perform_job(
      SyncCalDavCalendarWorker,
      Map.put(args, "calendar_integration_id", integration.id)
    )
  end

  # A Tier 1 server whose first calendar cannot be read, telling the test how each
  # calendar was asked for.
  defp stub_path1_failing(failure) do
    test_pid = self()
    path_a = path1()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      path = conn.request_path

      cond do
        body =~ "sync-collection" -> send(test_pid, {:read, path, :delta})
        body =~ "calendar-query" -> send(test_pid, {:read, path, :full})
        true -> :ok
      end

      xml =
        cond do
          conn.method == "PROPFIND" ->
            sync_token_propfind_xml("token-1")

          path == path_a ->
            unread(failure)

          body =~ "sync-collection" ->
            sync_collection_xml("#{path}event2.ics", ical_path2(), "token-2")

          true ->
            caldav_report_xml("#{path}event2.ics", ical_path2())
        end

      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, xml)
    end)
  end

  defp unread(:unreadable), do: caldav_report_xml("#{path1()}event1.ics", "")

  # Past the 8 MB a listing may have by its size alone.
  defp unread(:too_large) do
    caldav_report_xml("#{path1()}event1.ics", ical_path1()) <>
      String.duplicate(" ", 8 * 1024 * 1024)
  end

  # How each calendar was read since last asked, in order.
  defp reads do
    receive do
      {:read, path, how} -> [{path, how} | reads()]
    after
      0 -> []
    end
  end
end
