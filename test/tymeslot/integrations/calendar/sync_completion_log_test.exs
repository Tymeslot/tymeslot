defmodule Tymeslot.Integrations.Calendar.SyncCompletionLogTest do
  @moduledoc """
  The completion line of each provider's sync cycle, and of a live read for a
  booking page: at `:info` with its integration when the run read something,
  below it when there was nothing to read.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :logger

  import Mox
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.ExchangeSyncStubs
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync, as: CalDAVSync
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Exchange
  alias Tymeslot.Integrations.Calendar.Google
  alias Tymeslot.Integrations.Calendar.Ics
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LogCapture

  @empty_multistatus ~s(<?xml version="1.0"?><multistatus xmlns="DAV:">) <>
                       ~s(<sync-token>token-2</sync-token></multistatus>)

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    LogCapture.attach(logger_level: :debug, scope: :test)
    :ok
  end

  defp integration(attrs) do
    inserted = insert(:calendar_integration, attrs)
    {:ok, loaded} = CalendarIntegrationQueries.get(inserted.id)
    loaded
  end

  # The level and metadata of each line reading `message`, oldest first.
  defp lines(message) do
    for %{level: level, msg: msg, meta: meta} <- LogCapture.drain(),
        LogCapture.message_text(msg) == message,
        do: {level, meta}
  end

  defp answer(status, type, body) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn |> Conn.put_resp_header("content-type", type) |> Conn.send_resp(status, body)
    end)
  end

  describe "a Google delta" do
    setup do
      %{
        integration:
          integration(
            provider: "google",
            google_sync_token: "valid-token",
            default_booking_calendar_id: "primary",
            calendar_list: [%{"id" => "primary", "selected" => true, "name" => "Primary"}]
          )
      }
    end

    test "with nothing in it is a debug line", %{integration: integration} do
      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:ok, %{events: [], next_sync_token: "next"}}
      end)

      assert :ok = Google.SyncCycle.run(integration)

      assert [{:debug, %{event_count: 0}}] =
               lines("Incremental Google Calendar sync fetched events")
    end

    test "with a changed event is an info line", %{integration: %{id: id} = integration} do
      starts = DateTime.add(DateTime.utc_now(), 1, :day)

      event = %{
        "id" => "evt-1",
        "iCalUID" => "evt-1@google.com",
        "status" => "confirmed",
        "summary" => "Planning",
        "start" => %{"dateTime" => DateTime.to_iso8601(starts)},
        "end" => %{"dateTime" => starts |> DateTime.add(1, :hour) |> DateTime.to_iso8601()}
      }

      expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
        {:ok, %{events: [event], next_sync_token: "next"}}
      end)

      assert :ok = Google.SyncCycle.run(integration)

      assert [{:info, %{event_count: 1, calendar_integration_id: ^id}}] =
               lines("Incremental Google Calendar sync fetched events")
    end
  end

  describe "a CalDAV delta" do
    setup do
      %{
        integration:
          integration(
            provider: "caldav",
            caldav_sync_tier: 1,
            calendar_paths: [path1()],
            caldav_sync_tokens: %{path1() => "token-1"}
          )
      }
    end

    test "with nothing in it is a debug line", %{integration: integration} do
      answer(207, "application/xml", @empty_multistatus)

      assert {:ok, _reads} = CalDAVSync.run(integration, false)

      assert [{:debug, %{changed_count: 0, deleted_count: 0}}] =
               lines("CalDAV Tier 1 sync fetched changes")
    end

    test "with a changed event is an info line", %{integration: %{id: id} = integration} do
      answer(
        207,
        "application/xml",
        sync_collection_xml("#{path1()}event1.ics", ical_path1(), "token-2")
      )

      assert {:ok, _reads} = CalDAVSync.run(integration, false)

      assert [{:info, %{changed_count: 1, calendar_integration_id: ^id}}] =
               lines("CalDAV Tier 1 sync fetched changes")
    end
  end

  describe "a CalDAV full fetch" do
    setup do
      %{
        integration:
          integration(provider: "caldav", caldav_sync_tier: 3, calendar_paths: [path1()])
      }
    end

    test "of an empty calendar is a debug line", %{integration: integration} do
      answer(207, "application/xml", @empty_multistatus)

      assert {:ok, _reads} = CalDAVSync.run(integration, false)
      assert [{:debug, %{event_count: 0}}] = lines("CalDAV full fetch completed")
    end

    test "that read an event is an info line", %{integration: %{id: id} = integration} do
      ReqTest.stub(:tymeslot_http, &respond_to_dual_paths/1)

      assert {:ok, _reads} = CalDAVSync.run(integration, false)

      assert [{:info, %{event_count: 1, calendar_integration_id: ^id}}] =
               lines("CalDAV full fetch completed")
    end
  end

  describe "a calendar subscription" do
    setup do
      %{
        integration:
          integration(
            provider: "ics_url",
            base_url: "https://feeds.example.com",
            username_encrypted: nil,
            password_encrypted: nil,
            subscription_url_encrypted:
              Encryption.encrypt("https://feeds.example.com/log/basic.ics")
          )
      }
    end

    test "with no events is a debug line", %{integration: integration} do
      answer(200, "text/calendar", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nEND:VCALENDAR\r\n")

      assert :ok = Ics.SyncCycle.run(integration)
      assert [{:debug, %{event_count: 0}}] = lines("Calendar subscription refreshed")
    end

    test "that has not changed is a debug line after the read that filled it", %{
      integration: %{id: id} = integration
    } do
      ReqTest.stub(:tymeslot_http, fn conn ->
        if Conn.get_req_header(conn, "if-none-match") == [~s("v1")] do
          Conn.send_resp(conn, 304, "")
        else
          conn
          |> Conn.put_resp_header("content-type", "text/calendar")
          |> Conn.put_resp_header("etag", ~s("v1"))
          |> Conn.send_resp(200, future_ical("a@example.com"))
        end
      end)

      assert :ok = Ics.SyncCycle.run(integration)

      assert [{:info, %{event_count: 1, calendar_integration_id: ^id}}] =
               lines("Calendar subscription refreshed")

      assert :ok = Ics.SyncCycle.run(integration)
      assert [{:debug, _meta}] = lines("Calendar subscription unchanged")
    end
  end

  describe "an Exchange cycle" do
    @base_url "https://sync-log.example.com/EWS/Exchange.asmx"

    setup do
      ExchangeCase.reset_breaker(@base_url)

      %{
        integration:
          integration(
            provider: "exchange",
            base_url: @base_url,
            username_encrypted: Encryption.encrypt("user@example.com"),
            password_encrypted: Encryption.encrypt("secret"),
            provider_account_email: "user@example.com",
            calendar_list: []
          )
      }
    end

    test "that read nothing is a debug line", %{integration: integration} do
      ExchangeSyncStubs.stub_full_sync(
        intervals: [],
        find_item: ExchangeFixtures.empty_find_item_response()
      )

      assert :ok = Exchange.SyncCycle.run(integration)
      assert [{:debug, %{event_count: 0}}] = lines("Exchange calendar refreshed")
    end

    test "that read events is an info line", %{integration: %{id: id} = integration} do
      ExchangeSyncStubs.stub_full_sync()

      assert :ok = Exchange.SyncCycle.run(integration)

      assert [{:info, %{event_count: count, calendar_integration_id: ^id}}] =
               lines("Exchange calendar refreshed")

      assert count > 0
    end
  end

  describe "a live read for a booking page" do
    @message "Total fresh events found across all calendars"

    setup do
      user = insert(:user)

      integration(
        user: user,
        provider: "caldav",
        caldav_sync_tier: 3,
        calendar_paths: [path1()],
        calendar_list: [%{"id" => path1(), "path" => path1(), "selected" => true}]
      )

      %{user: user, range: {Date.utc_today(), Date.add(Date.utc_today(), 60)}}
    end

    test "that found nothing is a debug line", %{user: user, range: {from, to}} do
      answer(207, "application/xml", @empty_multistatus)

      assert {:ok, []} = EventFetcher.get_events_for_range_fresh(user.id, from, to)
      assert [{:debug, %{event_count: 0}}] = lines(@message)
    end

    test "that found events is one info line naming the host", %{
      user: %{id: user_id},
      range: {from, to}
    } do
      answer(
        207,
        "application/xml",
        caldav_report_xml("#{path1()}event1.ics", future_ical("busy@test"))
      )

      assert {:ok, [_event]} = EventFetcher.get_events_for_range_fresh(user_id, from, to)
      assert [{:info, %{event_count: 1, user_id: ^user_id}}] = lines(@message)
    end
  end
end
