defmodule Tymeslot.Integrations.Calendar.Outlook.DeltaSyncTest do
  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :mox_global

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Availability.Cache
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Outlook.DeltaSync
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LogCapture

  # The circuit breaker runs in a GenServer process that is separate from the
  # test process. Use global mode so mocks are visible from that process.
  setup :set_mox_global
  setup :verify_on_exit!

  defp outlook_integration(attrs) do
    defaults = [
      provider: "outlook",
      access_token_encrypted: Encryption.encrypt("test-access-token"),
      refresh_token_encrypted: Encryption.encrypt("test-refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    ]

    insert(:calendar_integration, Keyword.merge(defaults, attrs))
  end

  defp graph_event(overrides) do
    Map.merge(
      %{
        "id" => "graph-id-#{System.unique_integer([:positive])}",
        "iCalUId" => "ical-uid-#{System.unique_integer([:positive])}",
        "subject" => "Test Event",
        "body" => %{"content" => ""},
        "location" => %{"displayName" => ""},
        "showAs" => "busy",
        "sensitivity" => "normal",
        "isAllDay" => false,
        "isCancelled" => false,
        "responseStatus" => %{"response" => "accepted"},
        "start" => %{"dateTime" => "2024-03-15T14:00:00Z", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2024-03-15T15:00:00Z", "timeZone" => "UTC"},
        "organizer" => %{
          "emailAddress" => %{"address" => "org@example.com", "name" => "Organiser"}
        },
        "attendees" => [],
        "reminderMinutesBeforeStart" => 15,
        "recurrence" => nil,
        "seriesMasterId" => nil
      },
      overrides
    )
  end

  describe "fetch_and_apply/1 - happy path with events" do
    test "upserts events, persists new delta link, and broadcasts cache update" do
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old-token"
        )

      user_id = integration.user_id
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{user_id}")

      event1 = graph_event(%{"iCalUId" => "uid-event-1"})
      event2 = graph_event(%{"iCalUId" => "uid-event-2"})
      new_delta_link = "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=fresh"

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [event1, event2],
               "@odata.deltaLink" => new_delta_link
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)

      # Events should be upserted into the cache.
      assert {:ok, _event1} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "uid-event-1")

      assert {:ok, _event2} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "uid-event-2")

      # The new delta link should be persisted.
      {:ok, updated} = CalendarIntegrationQueries.get(integration.id)
      assert updated.graph_delta_link == new_delta_link

      # A cache-update broadcast should have been sent.
      assert_receive {:calendar_events_updated, ^user_id, uids}
      assert "uid-event-1" in uids
      assert "uid-event-2" in uids
    end
  end

  describe "fetch_and_apply/1 - a change the subscription never announced" do
    test "is held against the subscription" do
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=a",
          graph_subscription_id: "subscription-#{System.unique_integer([:positive])}",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
        )

      changed = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -10, :minute))

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [graph_event(%{"lastModifiedDateTime" => changed})],
               "@odata.deltaLink" =>
                 "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=b"
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)

      {:ok, updated} = CalendarIntegrationQueries.get(integration.id)
      assert updated.unannounced_change_seen_at
    end

    test "is not held against it in a calendar it does not watch" do
      link = "https://graph.microsoft.com/v1.0/me/calendars/team/calendarView/delta?$deltatoken=a"

      integration =
        outlook_integration(
          graph_calendar_feeds: %{"team" => %{"delta_link" => link}},
          graph_subscription_id: "subscription-#{System.unique_integer([:positive])}",
          graph_subscription_expires_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
        )

      changed = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -10, :minute))

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [graph_event(%{"lastModifiedDateTime" => changed})],
               "@odata.deltaLink" => link
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration, {:calendar, "team"})

      {:ok, updated} = CalendarIntegrationQueries.get(integration.id)
      assert updated.unannounced_change_seen_at == nil
    end
  end

  describe "fetch_and_apply/1 - ownership flagging" do
    test "marks a delta event that mirrors one of our meetings" do
      # The delta sweep used to write straight to the queries module, skipping
      # the ownership flagging every other cache write gets. A booking Tymeslot
      # wrote to an Outlook calendar carries a bare UUID uid (its calendar_uid), which the
      # payload-level origin check cannot recognise, so it cached as
      # server-owned and OfflineQueue-style recovery never applied to it.
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old-token"
        )

      insert(:meeting, calendar_integration_id: integration.id, calendar_uid: "uid-ours")

      ours = graph_event(%{"iCalUId" => "uid-ours"})
      theirs = graph_event(%{"iCalUId" => "uid-theirs"})

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [ours, theirs],
               "@odata.deltaLink" => "https://graph.microsoft.com/v1.0/me/calendarView/delta"
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)

      assert {:ok, %{created_by_tymeslot: true}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "uid-ours")

      assert {:ok, %{created_by_tymeslot: false}} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "uid-theirs")
    end
  end

  describe "fetch_and_apply/1 - removed events" do
    test "drops the cached event and tells the open grids" do
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old-token"
        )

      user_id = integration.user_id
      gone = graph_event(%{"id" => "graph-id-gone", "iCalUId" => "uid-gone"})

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [gone],
               "@odata.deltaLink" => "https://graph.microsoft.com/v1.0/me/calendarView/delta"
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)
      assert {:ok, _cached} = ProviderCalendarEventQueries.get_by_uid(integration.id, "uid-gone")

      Phoenix.PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{user_id}")

      # Graph reports a deletion as the bare id under `@removed`.
      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [
                 %{"id" => "graph-id-gone", "@removed" => %{"reason" => "deleted"}}
               ],
               "@odata.deltaLink" => "https://graph.microsoft.com/v1.0/me/calendarView/delta"
             })
         }}
      end)

      {:ok, integration} = CalendarIntegrationQueries.get(integration.id)
      assert :ok = DeltaSync.fetch_and_apply(integration)

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "uid-gone")

      assert_receive {:calendar_events_updated, ^user_id, ["uid-gone"]}
    end

    # A removal-only sweep upserts nothing, so the availability invalidation
    # the upsert path does never runs; the freed time has to be announced on
    # its own.
    test "invalidates the host's cached availability" do
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old-token"
        )

      key =
        Cache.availability_range_key(
          integration.user_id,
          ~D[2030-09-01],
          ~D[2030-09-07],
          "Etc/UTC",
          30,
          nil,
          nil
        )

      Cache.put(key, {:stale, :before_removal})

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [
                 %{"id" => "graph-id-gone", "@removed" => %{"reason" => "deleted"}}
               ],
               "@odata.deltaLink" => "https://graph.microsoft.com/v1.0/me/calendarView/delta"
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)

      assert Cache.get_or_compute(key, fn -> :recomputed end) == :recomputed
    end
  end

  describe "fetch_and_apply/1 - empty events" do
    test "persists new delta link without upserting any events" do
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=old-token"
        )

      new_delta_link =
        "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=fresh-empty"

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [],
               "@odata.deltaLink" => new_delta_link
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)

      {:ok, updated} = CalendarIntegrationQueries.get(integration.id)
      assert updated.graph_delta_link == new_delta_link
    end
  end

  describe "fetch_and_apply/1 - 410 expired delta link" do
    test "clears the stored delta link and reports a transient failure" do
      integration =
        outlook_integration(
          graph_delta_link:
            "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=expired"
        )

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 410, body: ~s({"error":"gone"})}}
      end)

      log =
        capture_log(fn ->
          assert {:error, :transient} = DeltaSync.fetch_and_apply(integration)
        end)

      assert log =~ "Outlook delta link expired"

      # The stored delta link must be cleared so the bootstrap path re-runs.
      {:ok, updated} = CalendarIntegrationQueries.get(integration.id)
      assert is_nil(updated.graph_delta_link)
    end
  end

  describe "fetch_and_apply/1 - nil delta link in response (I-17)" do
    test "does not overwrite a stored delta link when the response contains no link" do
      stored_link =
        "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=preserved"

      integration = outlook_integration(graph_delta_link: stored_link)

      # Response has events but neither @odata.deltaLink nor @odata.nextLink.
      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"value" => []})
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)

      # The stored link must be unchanged — nil must not overwrite it.
      {:ok, updated} = CalendarIntegrationQueries.get(integration.id)
      assert updated.graph_delta_link == stored_link
    end
  end

  describe "fetch_and_apply/1 - token refresh 3-tuple error" do
    # Regression: a 3-tuple api_error from refresh_token used to escape the
    # case clause in the fetch function and crash the caller. The fix wraps it
    # into the catch-all handle_fetch_result clause that logs and classifies it.
    test "logs and continues when token refresh returns an api_error 3-tuple" do
      insert(:calendar_integration,
        provider: "outlook",
        is_active: true,
        graph_delta_link:
          "https://graph.microsoft.com/v1.0/me/calendarView/delta?$skiptoken=fake-skiptoken",
        token_expires_at: nil
      )

      # Force refresh to return a 3-tuple api_error.
      expect(OutlookCalendarAPIMock, :refresh_token, fn _integration ->
        {:error, :api_error, "Token refresh failed"}
      end)

      # Without the 3-tuple fix, this raised CaseClauseError and the caller
      # would receive {:error, exception}.
      log =
        capture_log(fn ->
          integration =
            insert(:calendar_integration,
              provider: "outlook",
              is_active: true,
              graph_delta_link:
                "https://graph.microsoft.com/v1.0/me/calendarView/delta?$skiptoken=fake-skiptoken",
              token_expires_at: nil
            )

          assert {:error, :hard} = DeltaSync.fetch_and_apply(integration)
        end)

      assert log =~ "Outlook token refresh failed"
    end

    # A revoked refresh token is Graph refusing the credentials, which only
    # the owner can fix: told apart so the caller flags it, not retried.
    test "reports a refused refresh as unauthorised" do
      expect(OutlookCalendarAPIMock, :refresh_token, fn _integration ->
        {:error, :unauthorized, "invalid_grant"}
      end)

      integration = outlook_integration(graph_delta_link: nil, token_expires_at: nil)

      assert {:error, :unauthorized} = DeltaSync.fetch_and_apply(integration)
    end

    test "redacts a token carried in the refresh error before logging it" do
      LogCapture.attach()

      expect(OutlookCalendarAPIMock, :refresh_token, fn _integration ->
        {:error, :api_error, %{"error" => "server_error", "refresh_token" => "rt-leak"}}
      end)

      integration = outlook_integration(graph_delta_link: nil, token_expires_at: nil)

      assert {:error, :hard} = DeltaSync.fetch_and_apply(integration)

      %{meta: meta} = LogCapture.await_log("Outlook token refresh failed")

      assert meta.error =~ "server_error"
      refute meta.error =~ "rt-leak"
    end
  end

  describe "fetch_and_apply/1 - stale delta link with unsupported query parameters" do
    # A stored delta link written before the fix may carry $select/$expand —
    # Microsoft Graph rejects these on calendarView/delta with HTTP 400. The
    # module must strip them before reuse.
    test "strips unsupported query parameters from a stale stored delta link" do
      stale_delta_link =
        "https://graph.microsoft.com/v1.0/me/calendarView/delta?" <>
          "$deltatoken=stale-token&$select=id,subject&$expand=extendedProperties"

      integration =
        outlook_integration(graph_delta_link: stale_delta_link)

      expect(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
        assert String.contains?(url, "$deltatoken=stale-token")
        refute String.contains?(String.downcase(url), "$select")
        refute String.contains?(String.downcase(url), "$expand")

        {:ok,
         %Req.Response{
           status: 200,
           body:
             Jason.encode!(%{
               "value" => [],
               "@odata.deltaLink" =>
                 "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=fresh"
             })
         }}
      end)

      assert :ok = DeltaSync.fetch_and_apply(integration)
    end
  end

  describe "fetch_and_apply/1 - obsolete /events/delta link" do
    # Earlier bootstraps wrote a `/me/events/delta` link whose $deltatoken
    # froze the date window for the life of the integration — new events
    # outside that window never reached the cache. The module must detect
    # the obsolete endpoint, clear the link, and let the next sync run a
    # re-bootstrap via `/me/calendarView/delta`. No HTTP must be issued
    # against the bad URL.
    test "clears the link and reports a transient failure without any HTTP request" do
      obsolete_link =
        "https://graph.microsoft.com/v1.0/me/events/delta?$deltatoken=frozen-window"

      integration = outlook_integration(graph_delta_link: obsolete_link)

      # Mox would raise if any HTTP request fires — the obsolete link must
      # never be sent back to Graph.

      assert {:error, :transient} = DeltaSync.fetch_and_apply(integration)

      {:ok, reloaded} = CalendarIntegrationQueries.get(integration.id)
      assert is_nil(reloaded.graph_delta_link)
    end
  end

  describe "fetch_and_apply/1 - transient Graph failure" do
    # The failure behind the 2026-08-31 admin alert: Graph answered
    # calendarView/delta with an empty-bodied 500 three times in 70 seconds.
    # Nothing is wrong with the credentials or the stored link, so the class
    # must let the caller abandon a spent job to the next scheduled sweep
    # instead of raising an alert no operator here can act on.
    test "classifies a Graph 500 as transient and leaves the stored link intact" do
      link = "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=current"
      integration = outlook_integration(graph_delta_link: link)

      stub(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 500, body: ""}}
      end)

      log =
        capture_log(fn ->
          assert {:error, :transient} = DeltaSync.fetch_and_apply(integration)
        end)

      assert log =~ "Outlook delta fetch failed"

      # A 5xx says nothing about whether the delta link is still valid, so
      # clearing it would force a full re-bootstrap on every upstream blip.
      {:ok, reloaded} = CalendarIntegrationQueries.get(integration.id)
      assert reloaded.graph_delta_link == link
    end

    # Graph is asked five times in all: an open breaker spares it the sixth.
    test "repeated Graph failures open the breaker every Outlook account shares" do
      link = "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=current"

      expect(Tymeslot.HTTPClientMock, :request, 5, fn :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: ""}}
      end)

      capture_log(fn ->
        for _account <- 1..5 do
          integration = outlook_integration(graph_delta_link: link)
          assert {:error, :transient} = DeltaSync.fetch_and_apply(integration)
        end

        assert %{status: :open} = CalendarCircuitBreaker.status(:outlook)

        integration = outlook_integration(graph_delta_link: link)
        assert {:error, :transient} = DeltaSync.fetch_and_apply(integration)
      end)
    end

    test "another calendar's failure carries what Graph answered" do
      link = "https://graph.microsoft.com/v1.0/me/calendars/team/calendarView/delta?$deltatoken=a"
      feeds = %{"team" => %{"delta_link" => link}}
      integration = outlook_integration(graph_calendar_feeds: feeds)

      expect(Tymeslot.HTTPClientMock, :request, fn :get, _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: ""}}
      end)

      assert DeltaSync.fetch_and_apply(integration, {:calendar, "team"}) ==
               {:error, :transient,
                {:error, :server_error, "Graph answered the delta read with HTTP 503"}}
    end
  end
end
