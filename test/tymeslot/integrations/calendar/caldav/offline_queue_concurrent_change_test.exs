defmodule Tymeslot.Integrations.Calendar.CalDAV.OfflineQueueConcurrentChangeTest do
  @moduledoc """
  A queued CalDAV change against a sync that reads the server's own copy of
  the event before the change has reached it: the change must still arrive.
  """

  use Tymeslot.DataCase, async: true

  import Tymeslot.ConfigTestHelpers

  @moduletag :calendar
  @moduletag :integration

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalDAV.SyncReconciler
  alias Tymeslot.Integrations.Calendar.ICalParser

  @client %{
    base_url: "https://caldav.example.com",
    username: "user",
    password: "pass",
    calendar_paths: ["/cal/"],
    provider: :caldav
  }

  @start DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
  @finish DateTime.add(@start, 1, :hour)

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    %{integration: insert(:calendar_integration, provider: "caldav", calendar_paths: ["/cal/"])}
  end

  defp insert_queued(integration, uid, state, attrs) do
    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          calendar_integration: integration,
          uid: uid,
          provider: "caldav",
          provider_calendar_id: "/cal/",
          summary: "Queued title",
          start_at: DateTime.add(@start, 0, :microsecond),
          end_at: DateTime.add(@finish, 0, :microsecond),
          created_by_tymeslot: true,
          sync_state: state
        ],
        attrs
      )
    )
  end

  # Answers every request with `status`, reporting it to the test.
  defp stub_server(status) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      send(test_pid, {:request, conn.method, conn.request_path, body})
      Conn.send_resp(conn, status, "")
    end)
  end

  describe "a sync reading the event before the change has been sent" do
    # What the server still holds, read by a full fetch.
    defp full_fetch(integration, uid) do
      {:ok, [event]} =
        ICalParser.parse("""
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Test//EN
        BEGIN:VEVENT
        UID:#{uid}
        DTSTAMP:20260101T000000Z
        DTSTART:#{Calendar.strftime(DateTime.add(@start, -1, :day), "%Y%m%dT%H%M%SZ")}
        DTEND:#{Calendar.strftime(DateTime.add(@finish, -1, :day), "%Y%m%dT%H%M%SZ")}
        SUMMARY:Server title
        END:VEVENT
        END:VCALENDAR
        """)

      now = DateTime.utc_now()

      assert :ok =
               SyncReconciler.process_full_fetch(
                 integration,
                 [Map.merge(event, %{href: "/cal/#{uid}.ics", etag: "\"server\""})],
                 DateTime.add(now, -30, :day),
                 DateTime.add(now, 30, :day),
                 now,
                 "/cal/"
               )
    end

    defp assert_host_values_sent(integration, row) do
      stub_server(204)
      assert :ok = OfflineQueue.flush(integration, @client)

      assert_received {:request, "PUT", _path, body}
      assert body =~ "SUMMARY:Queued title"
      assert body =~ Calendar.strftime(@start, "%Y%m%dT%H%M%S")
      assert Repo.reload!(row).sync_state == "synced"
    end

    test "leaves the change for the next replay to send", %{integration: integration} do
      row =
        insert_queued(integration, "waiting", "locally_modified",
          provider_event_id: "/cal/waiting.ics",
          etag: "\"v1\"",
          synced_at: ~U[2026-01-01 00:00:00.000000Z]
        )

      stub_server(503)
      assert :ok = OfflineQueue.flush(integration, @client)
      assert_received {:request, "PUT", _path, _body}

      full_fetch(integration, "waiting")

      stored = Repo.reload!(row)
      assert %{summary: "Queued title", etag: "\"v1\"", raw_ical: nil} = stored
      assert stored.start_at == row.start_at
      # The deletion grace period is measured from here.
      assert DateTime.after?(stored.synced_at, row.synced_at)

      assert_host_values_sent(integration, row)
    end

    test "leaves a change that ran out of attempts for Retry to send", %{
      integration: integration
    } do
      row =
        insert_queued(integration, "stuck", "locally_modified",
          provider_event_id: "/cal/stuck.ics",
          etag: "\"v1\"",
          sync_attempts: 10
        )

      full_fetch(integration, "stuck")
      assert OfflineQueue.release_stuck(integration.id) == 1

      assert_host_values_sent(integration, row)
    end

    test "replaces the event once nothing waits to be sent", %{integration: integration} do
      row =
        insert_queued(integration, "idle", "synced", provider_event_id: "/cal/idle.ics")

      full_fetch(integration, "idle")

      assert Repo.reload!(row).summary == "Server title"
    end
  end
end
