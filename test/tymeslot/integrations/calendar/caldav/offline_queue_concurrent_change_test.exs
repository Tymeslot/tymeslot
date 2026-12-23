defmodule Tymeslot.Integrations.Calendar.CalDAV.OfflineQueueConcurrentChangeTest do
  @moduledoc """
  A queued CalDAV change against what else happens to its event: a newer
  change made while the queue is being replayed, and a sync that reads the
  server's own copy before the change has reached it. The change the host
  made last is the one that must arrive.
  """

  use Tymeslot.DataCase, async: true

  import Tymeslot.ConfigTestHelpers

  @moduletag :calendar
  @moduletag :integration

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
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

  defp insert_queued(integration, uid, state, attrs \\ []) do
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

  defp tag(row, action, event_data \\ %{}) do
    target = %{uid: row.uid, calendar_integration_id: row.calendar_integration_id}
    assert :ok = QueueWiring.tag(target, action, event_data)
  end

  defp newer_edit, do: %{summary: "Newer title", start_time: @start, end_time: @finish}

  # Answers every request with `status`, reporting it to the test, and runs
  # `meanwhile` while the first PUT or DELETE is under way.
  defp stub_server(status, meanwhile) do
    test_pid = self()
    writes = :counters.new(1, [])

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      send(test_pid, {:request, conn.method, conn.request_path, body})

      if conn.method in ["PUT", "DELETE"] do
        :counters.add(writes, 1, 1)
        if :counters.get(writes, 1) == 1, do: meanwhile.()
      end

      # A server never answers a delete with "created".
      answer = if conn.method == "DELETE" and status == 201, do: 204, else: status
      Conn.send_resp(conn, answer, "")
    end)
  end

  describe "a change queued while the event's own replay is under way" do
    test "an edit stays queued and is sent by the next cycle", %{integration: integration} do
      row = insert_queued(integration, "edited", "locally_modified", etag: "\"v1\"")
      stub_server(204, fn -> tag(row, :update, newer_edit()) end)

      assert :ok = OfflineQueue.flush(integration, @client)

      assert_received {:request, "PUT", _path, first}
      assert first =~ "SUMMARY:Queued title"

      assert %{sync_state: "locally_modified", summary: "Newer title"} = Repo.reload!(row)

      assert :ok = OfflineQueue.flush(integration, @client)

      assert_received {:request, "PUT", _path, second}
      assert second =~ "SUMMARY:Newer title"
      assert Repo.reload!(row).sync_state == "synced"
    end

    test "a cancellation of an event being created is sent by the next cycle", %{
      integration: integration
    } do
      row = insert_queued(integration, "cancelled", "locally_created")
      stub_server(201, fn -> tag(row, :delete) end)

      assert :ok = OfflineQueue.flush(integration, @client)
      assert Repo.reload!(row).sync_state == "locally_deleted"

      assert :ok = OfflineQueue.flush(integration, @client)

      assert_received {:request, "DELETE", "/cal/cancelled.ics", _body}
      assert Repo.reload(row) == nil
    end

    test "an event made again while its delete is sent keeps its row", %{
      integration: integration
    } do
      row = insert_queued(integration, "remade", "locally_deleted")
      stub_server(204, fn -> tag(row, :create, newer_edit()) end)

      assert :ok = OfflineQueue.flush(integration, @client)

      assert %{sync_state: "locally_created", summary: "Newer title"} = Repo.reload!(row)
    end

    test "is not charged with the failure of the replay it overtook", %{
      integration: integration
    } do
      row = insert_queued(integration, "refused", "locally_modified", etag: "\"v1\"")
      stub_server(403, fn -> tag(row, :update, newer_edit()) end)

      assert :ok = OfflineQueue.flush(integration, @client)

      assert %{sync_attempts: 0, sync_last_error: nil} = Repo.reload!(row)
    end
  end

  describe "a change to an event further down the queue" do
    setup %{integration: integration} do
      %{first: insert_queued(integration, "first", "locally_created")}
    end

    test "an event written directly meanwhile is not written over", %{integration: integration} do
      later = insert_queued(integration, "later", "locally_modified", etag: "\"v1\"")
      target = %{uid: "later", calendar_integration_id: integration.id}
      stub_server(201, fn -> QueueWiring.clear(target, nil) end)

      assert :ok = OfflineQueue.flush(integration, @client)

      assert_received {:request, "PUT", "/cal/first.ics", _body}
      refute_received {:request, _method, "/cal/later.ics", _body}
      assert Repo.reload!(later).sync_state == "synced"
    end

    test "a create cancelled meanwhile is not sent", %{integration: integration} do
      later = insert_queued(integration, "later", "locally_created")
      stub_server(201, fn -> tag(later, :delete) end)

      assert :ok = OfflineQueue.flush(integration, @client)

      refute_received {:request, "PUT", "/cal/later.ics", _body}
      assert_received {:request, "DELETE", "/cal/later.ics", _body}
      assert Repo.reload(later) == nil
    end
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
      stub_server(204, fn -> :ok end)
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

      stub_server(503, fn -> :ok end)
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
