defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.ErrorsTest do
  @moduledoc """
  Covers the CalDAV sync worker's error handling: provider authentication
  failures (401), missing calendar paths (404), sync-token expiry (410), the
  deletion circuit breaker, and a delta the server answered without any event
  data. Requests the server refuses are in `RefusedRequestsTest`.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.ClientManager
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  describe "perform/1 - auth failures" do
    test "returns :ok without retrying when CalDAV server returns 401" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1()]
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        Conn.send_resp(conn, 401, "Unauthorized")
      end)

      assert {:discard, reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert reason =~ "reauthentication"
    end
  end

  describe "perform/1 - calendar path no longer exists (HTTP 404)" do
    test "flags the integration for reconnection and discards when the booking path is gone" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1()]
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        Conn.send_resp(conn, 404, "Not Found")
      end)

      assert {:discard, reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert reason =~ "not found"

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert updated.needs_reauth == true
      assert updated.sync_error =~ "no longer exists"
    end

    # The badge reaches only owners who open the dashboard, so the flag has to
    # reach everyone else by email, carrying the same reason.
    test "emails the owner why the calendar needs reconnecting" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1()]
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        Conn.send_resp(conn, 404, "Not Found")
      end)

      assert {:discard, _reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      email_args = %{
        "action" => "send_integration_reauth_notification",
        "user_id" => user.id,
        "integration_id" => integration.id,
        "integration_type" => "calendar"
      }

      assert_enqueued(worker: EmailWorker, args: email_args)

      expect(EmailServiceMock, :send_integration_reauth_notification, fn sent_user,
                                                                         sent_integration,
                                                                         :calendar ->
        assert sent_user.id == user.id
        assert sent_integration.sync_error =~ "no longer exists"
        {:ok, "sent"}
      end)

      assert :ok = perform_job(EmailWorker, email_args)
    end

    test "flags the integration when the booking path is gone during Tier 1 delta sync" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1()],
          caldav_sync_tokens: %{path1() => "valid-sync-token"}
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        Conn.send_resp(conn, 404, "Not Found")
      end)

      assert {:discard, _reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert updated.needs_reauth == true
    end

    test "removes an extra path that is gone and completes the sync" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1(), path2()]
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        if conn.request_path == path1() do
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
        else
          Conn.send_resp(conn, 404, "Not Found")
        end
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert updated.calendar_paths == [path1()]
      assert updated.needs_reauth == false
    end

    # The booking calendar is the one the integration names, not the first
    # path: a read-only share can be listed before it.
    test "a gone read-only share listed first is deselected, not taken for the booking calendar" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path2(), path1()],
          default_booking_calendar_id: path1(),
          calendar_list: [
            %{id: path2(), path: path2(), name: "Shared", selected: true, read_only: true},
            %{id: path1(), path: path1(), name: "Bookings", selected: true}
          ]
        )

      stub_only_path1_exists()

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert updated.needs_reauth == false
      assert Enum.find(updated.calendar_list, &(&1.path == path2())).selected == false
      assert updated.calendar_paths == [path1()]
    end

    # Deselecting the booking calendar would leave the page offering times
    # whose bookings then fail to write; it is flagged for the owner instead.
    test "a gone booking calendar listed second is flagged, never deselected" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1(), path2()],
          default_booking_calendar_id: path2(),
          calendar_list: [
            %{id: path1(), path: path1(), name: "Personal", selected: true},
            %{id: path2(), path: path2(), name: "Bookings", selected: true}
          ]
        )

      stub_only_path1_exists()

      assert {:discard, _reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert updated.needs_reauth == true
      assert updated.sync_error =~ "no longer exists"
      assert Enum.find(updated.calendar_list, &(&1.path == path2())).selected == true
      assert path2() in updated.calendar_paths
    end

    # A calendar shared read-only and since unshared answers 404. Left
    # selected, it stays in the set availability reads, so every booking
    # page load fails closed on a calendar that no longer exists while the
    # sync reports healthy.
    test "deselects a selected calendar that is gone, so availability stops reading it" do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1(), path2()],
          calendar_list: [
            %{id: path1(), path: path1(), name: "Bookings", selected: true},
            %{id: path2(), path: path2(), name: "Shared", selected: true, read_only: true}
          ]
        )

      ReqTest.stub(:tymeslot_http, fn conn ->
        if conn.request_path == path1() do
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
        else
          Conn.send_resp(conn, 404, "Not Found")
        end
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert Enum.find(updated.calendar_list, &(&1.path == path2())).selected == false
      assert Enum.find(updated.calendar_list, &(&1.path == path1())).selected == true

      {clients, []} = ClientManager.availability_sources(user.id)
      assert Enum.flat_map(clients, & &1.client.calendar_paths) == [path1()]
    end
  end

  describe "perform/1 - sync token expiry" do
    test "410 clears the stale token and falls back to a full fetch" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1()],
          caldav_sync_tokens: %{path1() => "stale-sync-token"}
        )

      # The server no longer recognises the stored token, so it answers the
      # sync-collection REPORT with 410 and serves the calendar-query REPORT
      # the worker falls back to.
      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        if body =~ "sync-collection" do
          Conn.send_resp(conn, 410, "Gone")
        else
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
        end
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      updated =
        Repo.get!(Tymeslot.Integrations.Calendar.CalendarIntegrationSchema, integration.id)

      assert updated.caldav_sync_tokens == %{}

      assert {:ok, _event} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "event-from-path1@test")
    end

    test "sends the sync-collection REPORT with Depth: 0 as RFC 6578 requires" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1()],
          caldav_sync_tokens: %{path1() => "known-token"}
        )

      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        if body =~ "sync-collection" do
          send(test_pid, {:depth, Conn.get_req_header(conn, "depth")})
        end

        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
      end)

      assert :ok =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert_received {:depth, ["0"]}
    end
  end

  describe "perform/1 - deletion circuit breaker" do
    @empty_multistatus """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    </D:multistatus>
    """

    test "discards without retrying when the circuit breaker refuses a bulk deletion" do
      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 3,
          calendar_paths: [path1()]
        )

      # Confirmed an hour ago, so the refusal is still inside the grace period.
      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "cached@test",
        provider: "caldav",
        provider_calendar_id: path1(),
        provider_event_id: "#{path1()}cached.ics",
        start_at: DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:microsecond),
        end_at: DateTime.utc_now() |> DateTime.add(31, :day) |> DateTime.truncate(:microsecond),
        synced_at:
          DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:microsecond)
      )

      ReqTest.stub(:tymeslot_http, fn conn ->
        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, @empty_multistatus)
      end)

      # Retrying re-fetches the same empty listing and refuses identically, so
      # the job must not burn its remaining attempts or raise an admin alert.
      assert {:discard, reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert reason =~ "circuit breaker"
      # Nor is it recorded in error tracking: nobody has anything to fix.
      assert SyncCalDavCalendarWorker.expected_outcome?(reason)

      # The cache survived and the sync token was not advanced.
      assert {:ok, _event} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "cached@test")
    end
  end

  describe "perform/1 - sync-collection returned without event data" do
    setup do
      href = "#{path1()}event1.ics"

      integration =
        insert(:calendar_integration,
          provider: "caldav",
          is_active: true,
          caldav_sync_tier: 1,
          calendar_paths: [path1()],
          caldav_sync_tokens: %{path1() => "known-token"}
        )

      # Booked at the time `ical_path1/0` reports, so reading the event leaves
      # the meeting unchanged. Taking the withheld data for a deletion would
      # cancel it and email both parties.
      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: href,
          status: :confirmed,
          start_time: ~U[2099-12-15 10:00:00Z],
          end_time: ~U[2099-12-15 11:00:00Z]
        )

      %{integration: integration, meeting: meeting, href: href}
    end

    test "reads the changed event by href and moves the token on, with no full fetch", %{
      integration: integration,
      meeting: meeting,
      href: href
    } do
      serve_withheld_delta(href, &multistatus(&1, caldav_report_xml(href, ical_path1())))

      assert :ok = sync(integration)

      assert requests() == [{:delta, "known-token"}, {:multiget, [href]}]
      assert_event_cached(integration)
      assert Repo.reload!(meeting).status == :confirmed
      assert Repo.reload!(integration).caldav_sync_tokens == %{path1() => "new-token"}

      # The next cycle asks for what changed since, not for the same delta.
      assert :ok = sync(integration)
      assert [{:delta, "new-token"} | _rest] = requests()
    end

    test "drops a cached event the resource read by href no longer holds, once it is read whole",
         %{integration: integration, href: href} do
      cached = fn -> ProviderCalendarEventQueries.get_by_uid(integration.id, "former@test") end
      insert_confirmed_events(integration, path1(), ["former@test"])

      Repo.update_all(
        from(e in ProviderCalendarEventSchema, where: e.uid == "former@test"),
        set: [provider_event_id: href]
      )

      unreadable = "BEGIN:VEVENT\nUID:former@test\nDTSTART:garbage\nEND:VEVENT\nEND:VCALENDAR"
      partly = String.replace(ical_path1(), "END:VCALENDAR", unreadable)
      serve_withheld_delta(href, &multistatus(&1, caldav_report_xml(href, partly)))

      assert :ok = sync(integration)
      assert_event_cached(integration)
      assert {:ok, _event} = cached.()

      serve_withheld_delta(href, &multistatus(&1, caldav_report_xml(href, ical_path1())))

      assert :ok = sync(integration)
      assert {:error, :not_found} = cached.()
    end

    for {answer, label} <- [
          {:refused, "the server refuses"},
          {:gone, "answers 404 for the event"},
          {:left_out, "leaves the event out"}
        ] do
      test "falls back to a full fetch and keeps the token when #{label}", %{
        integration: integration,
        meeting: meeting,
        href: href
      } do
        serve_withheld_delta(href, &answer_by_href(&1, unquote(answer), href))

        assert :ok = sync(integration)

        assert requests() == [{:delta, "known-token"}, {:multiget, [href]}, :full_fetch]
        assert_event_cached(integration)

        reloaded = Repo.reload!(meeting)
        assert reloaded.status == :confirmed
        assert is_nil(reloaded.calendar_sync_status)

        assert Repo.reload!(integration).caldav_sync_tokens == %{path1() => "known-token"}
      end
    end
  end

  defp sync(integration),
    do: perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

  defp assert_event_cached(integration) do
    assert {:ok, _event} =
             ProviderCalendarEventQueries.get_by_uid(integration.id, "event-from-path1@test")
  end

  # Every delta names `href` with its etag alone. The event itself is there for
  # a full fetch, and by href as `by_href` answers. Each request is reported to
  # the test.
  defp serve_withheld_delta(href, by_href) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)

      cond do
        body =~ "sync-collection" ->
          [_all, token] = Regex.run(~r{<d:sync-token>(.*?)</d:sync-token>}, body)
          send(test_pid, {:request, {:delta, token}})
          multistatus(conn, sync_collection_etag_only_xml(href, "new-token"))

        body =~ "calendar-multiget" ->
          hrefs = Regex.scan(~r{<d:href>(.*?)</d:href>}, body, capture: :all_but_first)
          send(test_pid, {:request, {:multiget, List.flatten(hrefs)}})
          by_href.(conn)

        true ->
          send(test_pid, {:request, :full_fetch})
          multistatus(conn, caldav_report_xml(href, ical_path1()))
      end
    end)
  end

  defp answer_by_href(conn, :refused, _href), do: Conn.send_resp(conn, 403, "Forbidden")
  defp answer_by_href(conn, :left_out, _href), do: multistatus(conn, caldav_report_xml([]))

  defp answer_by_href(conn, :gone, href) do
    multistatus(conn, """
    <?xml version="1.0" encoding="UTF-8"?>
    <D:multistatus xmlns:D="DAV:">
      <D:response>
        <D:href>#{href}</D:href>
        <D:status>HTTP/1.1 404 Not Found</D:status>
      </D:response>
    </D:multistatus>
    """)
  end

  defp multistatus(conn, xml) do
    conn
    |> Conn.put_resp_header("content-type", "application/xml")
    |> Conn.send_resp(207, xml)
  end

  defp requests do
    receive do
      {:request, request} -> [request | requests()]
    after
      0 -> []
    end
  end

  defp stub_only_path1_exists do
    ReqTest.stub(:tymeslot_http, fn conn ->
      if conn.request_path == path1() do
        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
      else
        Conn.send_resp(conn, 404, "Not Found")
      end
    end)
  end
end
