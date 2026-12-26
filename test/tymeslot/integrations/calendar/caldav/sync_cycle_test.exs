defmodule Tymeslot.Integrations.Calendar.CalDAV.SyncCycleTest do
  @moduledoc """
  One CalDAV sync cycle (`CalDAV.Sync.run/2`), run without Oban: what it
  caches, and the outcome a failed one hands its caller with nothing
  recorded against the integration.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.CalendarGrid
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync, as: CalDAVSync
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    inserted =
      insert(:calendar_integration,
        provider: "caldav",
        is_active: true,
        needs_reauth: false,
        sync_error: nil,
        caldav_sync_tier: 3,
        calendar_paths: [path1(), path2()]
      )

    {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
    %{integration: integration}
  end

  defp cached_uids(integration) do
    Repo.all(
      from e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        select: e.uid,
        order_by: e.uid
    )
  end

  test "a full fetch caches every calendar path", %{integration: integration} do
    ReqTest.stub(:tymeslot_http, &respond_to_dual_paths/1)

    assert {:ok, _reads} = CalDAVSync.run(integration, true)
    assert cached_uids(integration) == ["event-from-path1@test", "event-from-path2@test"]
  end

  test "a refused credential is :unauthorized, with nothing recorded", %{
    integration: integration
  } do
    ReqTest.stub(:tymeslot_http, &Conn.send_resp(&1, 401, "Unauthorized"))

    assert {{:error, :unauthorized}, _reads} = CalDAVSync.run(integration, true)

    assert {:ok, %{needs_reauth: false, sync_error: nil}} =
             CalendarIntegrationQueries.get(integration.id)
  end

  describe "a calendar shared as busy times only" do
    # It answers calendar-query with 403, so its events are never asked for;
    # its busy periods, from the free-busy-query REPORT, are cached
    # `busy_only` under its path for the feed and the audit.
    defp sharing(paths_and_flags, attrs \\ []) do
      inserted =
        insert(
          :calendar_integration,
          Keyword.merge(
            [
              provider: "caldav",
              is_active: true,
              caldav_sync_tier: 3,
              calendar_paths: Enum.map(paths_and_flags, &elem(&1, 0)),
              calendar_list:
                for {path, free_busy_only?} <- paths_and_flags do
                  %{id: path, path: path, selected: true, free_busy_only: free_busy_only?}
                end
            ],
            attrs
          )
        )

      {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
      integration
    end

    # Tells `test_pid` of every request for the shared path; answers its
    # free-busy-query with `answer`, its calendar-query with 403.
    defp sharing_server(test_pid, answer) do
      fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        cond do
          conn.request_path != path2() ->
            respond_to_dual_paths(conn)

          body =~ "free-busy-query" ->
            send(test_pid, {:asked, :free_busy})
            answer.(conn)

          true ->
            send(test_pid, {:asked, :calendar_query})
            Conn.send_resp(conn, 403, "Forbidden")
        end
      end
    end

    defp vfreebusy(periods) do
      Enum.join(
        ["BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VFREEBUSY"] ++
          Enum.map(periods, &"FREEBUSY:#{&1}") ++ ["END:VFREEBUSY", "END:VCALENDAR", ""],
        "\r\n"
      )
    end

    defp tomorrow_at(hour) do
      Date.utc_today()
      |> Date.add(1)
      |> DateTime.new!(Time.new!(hour, 0, 0), "Etc/UTC")
    end

    defp period(hour), do: "#{Calendar.strftime(tomorrow_at(hour), "%Y%m%dT%H%M%SZ")}/PT1H"

    defp busy_rows(integration) do
      rows =
        Repo.all(
          from e in ProviderCalendarEventSchema,
            where:
              e.calendar_integration_id == ^integration.id and
                e.provider_calendar_id == ^path2(),
            select: {e.role, e.start_at},
            order_by: e.start_at
        )

      Enum.map(rows, fn {role, start_at} -> {role, DateTime.truncate(start_at, :second)} end)
    end

    defp serve(answer), do: ReqTest.stub(:tymeslot_http, sharing_server(self(), answer))

    defp answer_periods(periods),
      do: &Conn.send_resp(&1, 200, vfreebusy(periods))

    test "caches its busy periods, never asking for its events" do
      integration = sharing([{path1(), false}, {path2(), true}])
      serve(answer_periods([period(9), period(14)]))

      assert {:ok, _reads} = CalDAVSync.run(integration, true)

      assert busy_rows(integration) == [
               {"busy_only", tomorrow_at(9)},
               {"busy_only", tomorrow_at(14)}
             ]

      assert "event-from-path1@test" in cached_uids(integration)
      assert_received {:asked, :free_busy}
      refute_received {:asked, :calendar_query}

      # Busy time with nothing to show: the grid lists none of it.
      refute integration.id
             |> List.wrap()
             |> CalendarGrid.list_events_for_range(tomorrow_at(0), tomorrow_at(23))
             |> Enum.any?(&(&1.provider_calendar_id == path2()))
    end

    test "an answer with no busy periods clears them" do
      integration = sharing([{path2(), true}])
      serve(answer_periods([period(9)]))
      assert {:ok, _reads} = CalDAVSync.run(integration, false)
      assert [_busy] = busy_rows(integration)

      serve(answer_periods([]))
      assert {:ok, _reads} = CalDAVSync.run(integration, false)
      assert busy_rows(integration) == []
    end

    test "a refused read keeps the last periods and asks for no reconnect" do
      integration = sharing([{path2(), true}])
      serve(answer_periods([period(9)]))
      assert {:ok, _reads} = CalDAVSync.run(integration, false)

      serve(&Conn.send_resp(&1, 403, "Forbidden"))

      assert {{:error, {:free_busy_unreadable, _reason}}, _reads} =
               CalDAVSync.run(integration, false)

      assert [{"busy_only", _start}] = busy_rows(integration)

      assert {:ok, %{needs_reauth: false}} = CalendarIntegrationQueries.get(integration.id)
    end

    test "a refused read is recorded for health, never as a reason to reconnect" do
      integration = sharing([{path2(), true}])
      serve(&Conn.send_resp(&1, 403, "Forbidden"))

      assert {:discard, _reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      assert {:ok, %{needs_reauth: false, sync_error: sync_error}} =
               CalendarIntegrationQueries.get(integration.id)

      assert sync_error =~ "busy times only"
    end

    test "widened to a full share, its busy periods go and its events come" do
      integration = sharing([{path1(), false}, {path2(), true}])
      serve(answer_periods([period(9)]))
      assert {:ok, _reads} = CalDAVSync.run(integration, true)
      assert [{"busy_only", _start}] = busy_rows(integration)

      {:ok, widened} =
        integration
        |> Changeset.change(
          calendar_list: Enum.map(integration.calendar_list, &%{&1 | free_busy_only: false})
        )
        |> Repo.update()

      ReqTest.stub(:tymeslot_http, &respond_to_dual_paths/1)

      assert {:ok, _reads} = CalDAVSync.run(widened, true)
      refute Enum.any?(busy_rows(widened), &match?({"busy_only", _start}, &1))
      assert "event-from-path2@test" in cached_uids(widened)
    end

    test "refused credentials ask for a reconnect, as on any other read" do
      integration = sharing([{path2(), true}])
      serve(answer_periods([period(9)]))
      assert {:ok, _reads} = CalDAVSync.run(integration, false)

      serve(&Conn.send_resp(&1, 401, "Unauthorized"))

      assert {{:error, :unauthorized}, _reads} = CalDAVSync.run(integration, false)
      assert [{"busy_only", _start}] = busy_rows(integration)

      perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

      assert {:ok, %{needs_reauth: true}} = CalendarIntegrationQueries.get(integration.id)
    end

    test "periods it cannot cache fail the sync, not the calendar's read" do
      integration = sharing([{path2(), true}])

      # The integration goes while its answer is on the way: the rows have
      # nothing to belong to.
      serve(fn conn ->
        Repo.delete_all(
          from i in CalendarIntegrationSchema,
            where: i.id == ^integration.id
        )

        answer_periods([period(9)]).(conn)
      end)

      assert {{:error, reason}, _reads} = CalDAVSync.run(integration, false)
      refute match?({:free_busy_unreadable, _reason}, reason)
    end

    test "flushes changes queued earlier even with nothing else to sync" do
      integration = sharing([{path2(), true}])

      queued =
        insert(:provider_calendar_event,
          calendar_integration: integration,
          provider: "caldav",
          provider_calendar_id: path1(),
          provider_event_id: "#{path1()}queued.ics",
          uid: "queued",
          etag: "\"etag\"",
          sync_state: "locally_modified"
        )

      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        if conn.method == "PUT" do
          send(test_pid, :flushed)
          Conn.send_resp(conn, 204, "")
        else
          sharing_server(test_pid, answer_periods([])).(conn)
        end
      end)

      assert {:ok, _reads} = CalDAVSync.run(integration, false)
      assert_received :flushed
      assert Repo.reload!(queued).sync_state == "synced"
    end
  end

  describe "a calendar listed without its events' data" do
    # Path 1 answers every resource with no calendar data; path 2 is healthy.
    defp withhold_path1(conn) do
      if conn.request_path == path1() do
        conn
        |> Conn.put_resp_header("content-type", "application/xml")
        |> Conn.send_resp(
          207,
          caldav_report_xml([{"#{path1()}a.ics", ""}, {"#{path1()}b.ics", ""}])
        )
      else
        respond_to_dual_paths(conn)
      end
    end

    # Older than the deletion breaker's grace period, after which an empty
    # listing is believed and its events are deleted.
    defp cache_unconfirmed_for_two_days(integration, uids) do
      insert_confirmed_events(integration, path1(), uids)

      Repo.update_all(
        from(e in ProviderCalendarEventSchema,
          where: e.calendar_integration_id == ^integration.id
        ),
        set: [synced_at: DateTime.add(DateTime.utc_now(:microsecond), -2, :day)]
      )
    end

    test "fails the cycle, keeps its cached events and still syncs the others", %{
      integration: integration
    } do
      cache_unconfirmed_for_two_days(integration, ["a@test", "b@test"])
      ReqTest.stub(:tymeslot_http, &withhold_path1/1)

      assert {{:error, :unreadable_calendar_data}, _reads} = CalDAVSync.run(integration, true)
      assert cached_uids(integration) == ["a@test", "b@test", "event-from-path2@test"]
    end

    test "caches the events when the server gives their data by href", %{
      integration: integration
    } do
      cache_unconfirmed_for_two_days(integration, ["a@test", "gone@test"])

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        if body =~ "calendar-multiget" do
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(
            207,
            caldav_report_xml([
              {"#{path1()}a.ics", upcoming_ical("a@test")},
              {"#{path1()}b.ics", upcoming_ical("b@test")}
            ])
          )
        else
          withhold_path1(conn)
        end
      end)

      assert {:ok, _reads} = CalDAVSync.run(integration, true)
      assert cached_uids(integration) == ["a@test", "b@test", "event-from-path2@test"]
    end

    defp upcoming_ical(uid) do
      day = DateTime.utc_now() |> DateTime.add(1, :day) |> Calendar.strftime("%Y%m%d")

      """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:#{uid}
      DTSTART:#{day}T100000Z
      DTEND:#{day}T110000Z
      SUMMARY:Upcoming
      END:VEVENT
      END:VCALENDAR
      """
    end

    test "ends the job without a retry, telling the owner", %{integration: integration} do
      cache_unconfirmed_for_two_days(integration, ["a@test", "b@test"])
      ReqTest.stub(:tymeslot_http, &withhold_path1/1)

      assert {:discard, reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id,
                 "force_full_fetch" => true
               })

      assert SyncCalDavCalendarWorker.expected_outcome?(reason)

      assert {:ok, %{needs_reauth: false, sync_error: sync_error, last_full_sync_at: nil}} =
               CalendarIntegrationQueries.get(integration.id)

      assert sync_error =~ "could not understand"
    end
  end

  describe "a calendar listed with one event that cannot be read" do
    # Path 1 lists `entries`, with `verdict` after them; path 2 is healthy.
    # A search of the account for one event finds it in neither.
    defp list_path1(entries, verdict \\ "") do
      body =
        entries
        |> caldav_report_xml()
        |> String.replace("</D:multistatus>", verdict <> "</D:multistatus>")

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, request, conn} = Conn.read_body(conn)

        cond do
          conn.method == "PROPFIND" -> search(conn, :propfind, request)
          request =~ "text-match" -> search(conn, :report, request)
          conn.request_path == path1() -> send_xml(conn, body)
          true -> respond_to_dual_paths(conn)
        end
      end)
    end

    defp search(conn, method, request) do
      account = %{calendars: [path1(), path2()]}
      {:ok, response} = CalDAVAccountStub.answer(account, method, conn.request_path, request)
      send_xml(conn, response.body)
    end

    defp send_xml(conn, body) do
      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, body)
    end

    # A booking is cancelled by the second sync to find its event gone.
    defp run_until_settled(integration) do
      assert {{:error, :booking_checks_outstanding}, _reads} = CalDAVSync.run(integration, true)
      freeze_clock(DateTime.add(DateTime.utc_now(), 2, :minute))
      assert {:ok, _reads} = CalDAVSync.run(integration, true)
    end

    defp meeting_for(integration, uid, days_ahead) do
      start_time = DateTime.add(DateTime.utc_now(:second), days_ahead, :day)

      insert(:meeting,
        calendar_integration_id: integration.id,
        organizer_user_id: integration.user_id,
        calendar_uid: uid,
        provider_event_id: nil,
        status: :confirmed,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour)
      )
    end

    test "keeps its cached event and its meeting, while an event no longer listed goes", %{
      integration: integration
    } do
      uids = ["a@test", "b@test", "garbled@test", "gone@test"]
      insert_confirmed_events(integration, path1(), uids)
      kept = meeting_for(integration, "garbled@test", 30)
      cancelled = meeting_for(integration, "gone@test", 31)

      list_path1([
        {"#{path1()}a@test.ics", future_ical("a@test")},
        {"#{path1()}b@test.ics", future_ical("b@test")},
        # The server is free to spell the href its own way.
        {"https://dav.example.com#{path1()}garbled%40test.ics", "not iCalendar"}
      ])

      run_until_settled(integration)

      assert cached_uids(integration) ==
               ["a@test", "b@test", "event-from-path2@test", "garbled@test"]

      assert Repo.reload!(kept).status == :confirmed
      assert Repo.reload!(cancelled).status == :cancelled
    end

    test "keeps the event and its meeting when the data is iCalendar but the event malformed", %{
      integration: integration
    } do
      malformed = %{
        "no-start@test" => &String.replace(&1, ~r/DTSTART:.*/, "DTSTART:whenever"),
        "no-uid@test" => &String.replace(&1, ~r/UID:.*/, "X-UID:none"),
        # Read by the parser, and refused as an event.
        "blank-uid@test" => &String.replace(&1, ~r/UID:.*/, "UID:")
      }

      uids = Map.keys(malformed)
      insert_confirmed_events(integration, path1(), ["a@test", "gone@test" | uids])

      kept =
        uids |> Enum.with_index(30) |> Enum.map(fn {u, d} -> meeting_for(integration, u, d) end)

      cancelled = meeting_for(integration, "gone@test", 40)

      list_path1([
        {"#{path1()}a@test.ics", future_ical("a@test")}
        | Enum.map(malformed, fn {uid, spoil} ->
            {"#{path1()}#{uid}.ics", spoil.(future_ical(uid))}
          end)
      ])

      run_until_settled(integration)

      assert cached_uids(integration) ==
               Enum.sort(["a@test", "event-from-path2@test" | uids])

      assert Enum.map(kept, &Repo.reload!(&1).status) == [:confirmed, :confirmed, :confirmed]
      assert Repo.reload!(cancelled).status == :cancelled
    end

    test "does not fail a calendar whose only event is malformed", %{integration: integration} do
      insert_confirmed_events(integration, path1(), ["only@test"])

      list_path1([
        {"#{path1()}only@test.ics",
         String.replace(future_ical("only@test"), ~r/DTSTART:.*/, "DTSTART:whenever")}
      ])

      assert {:ok, _reads} = CalDAVSync.run(integration, true)
      assert cached_uids(integration) == ["event-from-path2@test", "only@test"]
    end

    test "changes nothing when the server cut the listing short", %{integration: integration} do
      uids = ["a@test", "b@test", "c@test", "left-out@test"]
      insert_confirmed_events(integration, path1(), uids)
      meeting = meeting_for(integration, "left-out@test", 30)

      list_path1(
        for(uid <- uids -- ["left-out@test"], do: {"#{path1()}#{uid}.ics", future_ical(uid)}),
        """
        <D:response>
          <D:href>#{path1()}</D:href>
          <D:status>HTTP/1.1 507 Insufficient Storage</D:status>
        </D:response>
        """
      )

      assert {{:error, :unreadable_calendar_data}, _reads} = CalDAVSync.run(integration, true)
      assert cached_uids(integration) == Enum.sort(["event-from-path2@test" | uids])
      assert Repo.reload!(meeting).status == :confirmed
    end

    test "keeps every cached occurrence of a series it could not read", %{
      integration: integration
    } do
      insert_confirmed_events(integration, path1(), ["a@test", "s@test_1", "s@test_2"])

      Repo.update_all(
        from(e in ProviderCalendarEventSchema, where: like(e.uid, "s@test%")),
        set: [provider_event_id: "#{path1()}series.ics"]
      )

      list_path1([
        {"#{path1()}a@test.ics", future_ical("a@test")},
        {"#{path1()}series.ics", ""}
      ])

      assert {:ok, _reads} = CalDAVSync.run(integration, true)

      assert cached_uids(integration) ==
               ["a@test", "event-from-path2@test", "s@test_1", "s@test_2"]
    end
  end

  test "a server that does not answer is the cycle's outcome", %{integration: integration} do
    ReqTest.stub(:tymeslot_http, &ReqTest.transport_error(&1, :timeout))

    assert {{:error, reason}, _reads} = CalDAVSync.run(integration, true)
    assert reason in [:timeout, :server_unresponsive, :network_error]
    assert cached_uids(integration) == []
  end
end
