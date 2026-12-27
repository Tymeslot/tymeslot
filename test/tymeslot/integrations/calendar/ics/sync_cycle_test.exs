defmodule Tymeslot.Integrations.Calendar.Ics.SyncCycleTest do
  @moduledoc """
  One feed refresh, run without Oban: the full replacement it writes, and
  the outcome a failed one hands its caller with nothing recorded against
  the integration.
  """

  use Tymeslot.DataCase, async: true

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  @moduletag :calendar
  @moduletag :integrations

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Ics.SyncCycle
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Security.Encryption

  @feed_url "https://feeds.example.com/cycle/basic.ics"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    inserted =
      insert(:calendar_integration,
        provider: "ics_url",
        base_url: "https://feeds.example.com",
        username_encrypted: nil,
        password_encrypted: nil,
        subscription_url_encrypted: Encryption.encrypt(@feed_url),
        sync_error: nil,
        needs_reauth: false
      )

    {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
    %{integration: integration}
  end

  defp stub_feed(body, status \\ 200) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "text/calendar")
      |> Conn.send_resp(status, body)
    end)
  end

  defp feed(uids) do
    start = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)
    uids |> Enum.map(&{&1, start, DateTime.add(start, 1, :hour)}) |> feed_of()
  end

  # A feed of `{uid, start, finish}` events, all-day for dates.
  defp feed_of(events) do
    events =
      Enum.map_join(events, "\n", fn {uid, start, finish} ->
        "BEGIN:VEVENT\nUID:#{uid}\nDTSTART#{ical(start)}\nDTEND#{ical(finish)}\n" <>
          "SUMMARY:Busy\nEND:VEVENT"
      end)

    "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//Test//EN\n#{events}\nEND:VCALENDAR\n"
  end

  defp ical(%DateTime{} = at), do: Calendar.strftime(at, ":%Y%m%dT%H%M%SZ")
  defp ical(%Date{} = date), do: Calendar.strftime(date, ";VALUE=DATE:%Y%m%d")

  # Serves `body` with an ETag, and a 304 to a request that names it. Each
  # request is reported to the test as `{:requested, if_none_match}`.
  defp stub_conditional_feed(body) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      asked = Conn.get_req_header(conn, "if-none-match")
      send(test_pid, {:requested, asked})

      if asked == [~s("v1")] do
        Conn.send_resp(conn, 304, "")
      else
        conn |> Conn.put_resp_header("etag", ~s("v1")) |> Conn.send_resp(200, body)
      end
    end)
  end

  defp backdate_sync(integration) do
    long_ago = ~U[2026-01-01 00:00:00Z]

    {:ok, _updated} =
      CalendarIntegrationQueries.update_sync_state(integration, %{
        last_external_sync_at: long_ago,
        last_full_sync_at: long_ago
      })

    long_ago
  end

  # Everything cached, however far away.
  defp cached(integration) do
    ProviderCalendarEventQueries.list_for_range(
      [integration.id],
      ~U[2000-01-01 00:00:00Z],
      ~U[2100-01-01 00:00:00Z]
    )
  end

  defp cached_uids(integration), do: integration |> cached() |> Enum.map(& &1.uid) |> Enum.sort()

  test "replaces the cache with the feed and stamps a full read", %{integration: integration} do
    stub_feed(feed(["a@example.com", "b@example.com"]))
    assert :ok = SyncCycle.run(integration)

    stub_feed(feed(["b@example.com"]))
    assert :ok = SyncCycle.run(integration)

    assert cached_uids(integration) == ["b@example.com"]

    assert {:ok, %{last_external_sync_at: %DateTime{}, last_full_sync_at: %DateTime{}}} =
             CalendarIntegrationQueries.get(integration.id)
  end

  describe "a feed that has not changed" do
    test "is a successful sync that leaves the cache alone", %{integration: integration} do
      stub_conditional_feed(feed(["a@example.com"]))
      assert :ok = SyncCycle.run(integration)
      assert_received {:requested, []}

      long_ago = backdate_sync(integration)
      [%{synced_at: written_at}] = cached(integration)

      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{integration.user_id}")

      assert :ok = SyncCycle.run(integration)

      assert_received {:requested, [~s("v1")]}
      assert [%{synced_at: ^written_at}] = cached(integration)
      assert_received {:calendar_sync_complete, _user_id, _integration_id}

      {:ok, synced} = CalendarIntegrationQueries.get(integration.id)
      assert DateTime.after?(synced.last_external_sync_at, long_ago)
      assert DateTime.after?(synced.last_full_sync_at, long_ago)
    end

    test "is found by its body where the publisher ignores the conditions", %{
      integration: integration
    } do
      stub_feed(feed(["a@example.com"]))
      assert :ok = SyncCycle.run(integration)

      # A second write would stamp the row again.
      [%{synced_at: written_at}] = cached(integration)
      assert :ok = SyncCycle.run(integration)
      assert [%{synced_at: ^written_at}] = cached(integration)
    end

    test "is read in full once the cache holds nothing of it", %{integration: integration} do
      stub_conditional_feed(feed(["a@example.com"]))
      assert :ok = SyncCycle.run(integration)

      # What pruning leaves of a cache whose events are all over.
      {:ok, 0} = IntegrationCacheQueries.replace_cached_rows(integration.id, :all, [])

      assert :ok = SyncCycle.run(integration)
      assert cached_uids(integration) == ["a@example.com"]
      assert_received {:requested, []}
      assert_received {:requested, []}
    end

    # Only a full read expands a recurring event over the days since the last.
    test "is read in full again a day after the last full read, however often it was asked for",
         %{integration: integration} do
      stub_conditional_feed(feed(["a@example.com"]))
      assert :ok = SyncCycle.run(integration)
      assert_received {:requested, []}
      [%{synced_at: written_at}] = cached(integration)
      assert_in_delta ms_until_full_read(integration), :timer.hours(24), :timer.minutes(1)

      pass_time_until_full_read(integration, :timer.minutes(5))
      assert :ok = SyncCycle.run(integration)
      assert_received {:requested, [~s("v1")]}
      assert ms_until_full_read(integration) <= :timer.minutes(5)

      pass_time_until_full_read(integration, 0)
      assert :ok = SyncCycle.run(integration)
      assert_received {:requested, []}
      assert [%{synced_at: rewritten_at}] = cached(integration)
      assert DateTime.after?(rewritten_at, written_at)
    end

    # What the feed looked like is remembered until a monotonic time, which no
    # test clock moves.
    defp ms_until_full_read(integration) do
      [{_key, _validator, expires_at}] =
        :ets.match_object(:ics_feed_validators, {{integration.id, :_}, :_, :_})

      expires_at - System.monotonic_time(:millisecond)
    end

    defp pass_time_until_full_read(integration, ms_left) do
      [{key, _validator, _expires_at}] =
        :ets.match_object(:ics_feed_validators, {{integration.id, :_}, :_, :_})

      expires_at = System.monotonic_time(:millisecond) + ms_left
      true = :ets.update_element(:ics_feed_validators, key, {3, expires_at})
    end

    test "is read in full when asked to", %{integration: integration} do
      stub_conditional_feed(feed(["a@example.com"]))
      assert :ok = SyncCycle.run(integration)
      [%{synced_at: written_at}] = cached(integration)

      assert :ok = SyncCycle.run(integration, full: true)
      assert [%{synced_at: rewritten_at}] = cached(integration)
      assert DateTime.after?(rewritten_at, written_at)
      refute_received {:requested, [_etag]}
    end
  end

  describe "the range cached" do
    setup do
      {range_start, range_end} = Sync.window()
      %{range_start: DateTime.truncate(range_start, :second), range_end: range_end}
    end

    test "leaves out only what ended before the sync window, however far ahead the rest", ctx do
      %{integration: integration, range_start: from, range_end: to} = ctx
      first_day = DateTime.to_date(from)
      hours = &DateTime.add(&1, &2, :hour)

      stub_feed(
        feed_of([
          {"ended@example.com", hours.(from, -48), hours.(from, -24)},
          {"running@example.com", hours.(from, -48), hours.(from, 24)},
          {"inside@example.com", hours.(from, 24), hours.(from, 25)},
          {"beyond@example.com", hours.(to, 24), hours.(to, 25)},
          {"ended-day@example.com", Date.add(first_day, -3), Date.add(first_day, -2)},
          {"running-day@example.com", Date.add(first_day, -3), Date.add(first_day, 2)}
        ])
      )

      assert :ok = SyncCycle.run(integration)

      assert cached_uids(integration) ==
               [
                 "beyond@example.com",
                 "inside@example.com",
                 "running-day@example.com",
                 "running@example.com"
               ]
    end

    test "counts events beyond the sync window as cached ones", ctx do
      %{integration: integration, range_end: to} = ctx
      far = to |> DateTime.add(30, :day) |> DateTime.truncate(:second)

      stub_conditional_feed(feed_of([{"far@example.com", far, DateTime.add(far, 1, :hour)}]))

      assert :ok = SyncCycle.run(integration)
      assert :ok = SyncCycle.run(integration)
      assert_received {:requested, []}
      assert_received {:requested, [~s("v1")]}

      stub_feed(feed([]))
      assert {:error, :empty_feed_with_populated_cache} = SyncCycle.run(integration)
      assert cached_uids(integration) == ["far@example.com"]
    end

    test "leaves the nightly prune nothing to delete", ctx do
      %{integration: integration, range_start: from} = ctx

      stub_feed(
        feed_of([
          {"old@example.com", DateTime.add(from, -90, :day), DateTime.add(from, -89, :day)},
          {"new@example.com", DateTime.add(from, 90, :day), DateTime.add(from, 91, :day)}
        ])
      )

      assert :ok = SyncCycle.run(integration)

      assert IntegrationCacheQueries.prune_ended_before(from) == %{}
      assert cached_uids(integration) == ["new@example.com"]
    end

    test "empties the cache for a feed left with only old events", ctx do
      %{integration: integration, range_start: from} = ctx

      stub_feed(feed(["a@example.com"]))
      assert :ok = SyncCycle.run(integration)

      stub_feed(
        feed_of([{"old@example.com", DateTime.add(from, -9, :day), DateTime.add(from, -8, :day)}])
      )

      assert :ok = SyncCycle.run(integration)
      assert cached_uids(integration) == []
    end
  end

  test "a revoked feed URL is :unauthorised, with nothing recorded", %{integration: integration} do
    stub_feed("Forbidden", 403)

    assert {:error, :unauthorised} = SyncCycle.run(integration)

    assert {:ok, %{needs_reauth: false, sync_error: nil}} =
             CalendarIntegrationQueries.get(integration.id)
  end

  describe "a feed redirecting to another server on a port the rule refuses" do
    setup do
      with_scoped_config(:tymeslot, :environment, :prod)
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, false)
      with_scoped_config(:tymeslot, :dns_resolver_module, Tymeslot.DnsResolverMock)
      stub(Tymeslot.DnsResolverMock, :resolve_public, fn _url, _opts -> {:ok, []} end)

      ReqTest.stub(:tymeslot_http, fn
        %{host: "feeds.example.com"} = conn ->
          conn
          |> Conn.put_resp_header("location", "https://cdn.example.net:9443/basic.ics")
          |> Conn.send_resp(302, "")

        %{host: "cdn.example.net", port: 9443} = conn ->
          conn
          |> Conn.put_resp_header("content-type", "text/calendar")
          |> Conn.send_resp(200, feed(["a@example.com"]))
      end)

      :ok
    end

    test "syncs a subscription saved before the rule", %{integration: integration} do
      {:ok, exempt} =
        integration
        |> Changeset.change(redirect_port_rule_exempt: true)
        |> Repo.update()

      assert :ok = SyncCycle.run(exempt)
      assert cached_uids(exempt) == ["a@example.com"]
    end

    test "refuses a subscription saved since", %{integration: integration} do
      refute integration.redirect_port_rule_exempt
      assert {:error, {:blocked, :port}} = SyncCycle.run(integration)
      assert cached_uids(integration) == []
    end
  end

  test "an empty feed over a populated cache is refused", %{integration: integration} do
    stub_feed(feed(["a@example.com"]))
    assert :ok = SyncCycle.run(integration)

    stub_feed(feed([]))
    assert {:error, :empty_feed_with_populated_cache} = SyncCycle.run(integration)
    assert cached_uids(integration) == ["a@example.com"]
  end
end
