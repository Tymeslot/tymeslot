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

  # Everything cached, inside the sync window or not.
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

  describe "the sync window" do
    setup do
      {range_start, range_end} = Sync.window()
      %{range_start: DateTime.truncate(range_start, :second), range_end: range_end}
    end

    test "keeps what overlaps it and leaves out what does not", ctx do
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
               ["inside@example.com", "running-day@example.com", "running@example.com"]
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
