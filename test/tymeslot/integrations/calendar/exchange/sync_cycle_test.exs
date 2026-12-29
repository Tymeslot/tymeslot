defmodule Tymeslot.Integrations.Calendar.Exchange.SyncCycleTest do
  @moduledoc """
  One Exchange sync cycle, run without Oban: the two reads, the order they
  run in, the bookkeeping of a completed cycle, and the outcome a failed one
  hands its caller with nothing recorded against the integration.
  """

  use Tymeslot.DataCase, async: true

  import ExUnit.CaptureLog
  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs
  import Tymeslot.Factory

  @moduletag :calendar
  @moduletag :integrations

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Exchange.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Security.Encryption

  @base_url "https://cycle.example.com/EWS/Exchange.asmx"

  setup do
    freeze_clock_before_fixtures()
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    ExchangeCase.reset_breaker(@base_url)

    inserted =
      insert(:calendar_integration,
        provider: "exchange",
        base_url: @base_url,
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        provider_account_email: "user@example.com",
        calendar_list: [],
        sync_error: nil,
        needs_reauth: false
      )

    {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
    %{integration: integration}
  end

  defp rows(integration, role) do
    CalendarEventQueries.any_in_range?(integration.id, role, window_start(), window_end())
  end

  test "a completed cycle writes both halves and stamps a full read", %{integration: integration} do
    stub_full_sync()

    assert :ok = SyncCycle.run(integration)

    assert rows(integration, "busy_only")
    assert rows(integration, "display_only")

    assert {:ok, %{last_external_sync_at: %DateTime{}, last_full_sync_at: %DateTime{}}} =
             CalendarIntegrationQueries.get(integration.id)
  end

  describe "another person's mailbox" do
    @own "user@example.com"
    @alex "alex@example.com"
    @alex_interval {"2026-09-03T11:00:00Z", "2026-09-03T12:00:00Z"}

    test "has its busy time cached under their calendar, apart from the login's own", %{
      integration: integration
    } do
      stub_full_sync(intervals: %{@own => [default_interval()], @alex => [@alex_interval]})
      integration = put_alex_calendar(integration, blocks_availability: true)

      assert :ok = SyncCycle.run(integration)

      assert busy_rows(integration) == [
               {"alex-cal", "2026-09-03T11:00:00.000000Z"},
               {"mailbox", "2026-09-03T09:00:00.000000Z"}
             ]
    end

    test "refusing the login keeps its last busy time and the login's own is still cached", %{
      integration: integration
    } do
      stub_full_sync(intervals: %{@own => [default_interval()], @alex => [@alex_interval]})
      integration = put_alex_calendar(integration, blocks_availability: true)
      assert :ok = SyncCycle.run(integration)

      stub_full_sync(
        intervals: %{
          @own => [{"2026-09-04T09:00:00Z", "2026-09-04T10:00:00Z"}],
          @alex => {:refused, "ErrorNoFreeBusyAccess"}
        }
      )

      assert {:error, {:delegated_mailbox_unreachable, @alex, :permission}} =
               SyncCycle.run(integration)

      assert busy_rows(integration) == [
               {"alex-cal", "2026-09-03T11:00:00.000000Z"},
               {"mailbox", "2026-09-04T09:00:00.000000Z"}
             ]
    end

    test "a timeout keeps its last busy time and is named as its own failure", %{
      integration: integration
    } do
      stub_full_sync(intervals: %{@own => [default_interval()], @alex => [@alex_interval]})
      integration = put_alex_calendar(integration, blocks_availability: true)
      assert :ok = SyncCycle.run(integration)

      stub_full_sync(
        intervals: %{
          @own => [{"2026-09-04T09:00:00Z", "2026-09-04T10:00:00Z"}],
          @alex => {:transport_error, :timeout}
        }
      )

      assert {:error, {:delegated_mailbox_unreachable, @alex, _timeout}} =
               SyncCycle.run(integration)

      assert busy_rows(integration) == [
               {"alex-cal", "2026-09-03T11:00:00.000000Z"},
               {"mailbox", "2026-09-04T09:00:00.000000Z"}
             ]
    end

    test "an empty answer over its cached busy time keeps it, naming the mailbox", %{
      integration: integration
    } do
      stub_full_sync(intervals: %{@own => [default_interval()], @alex => [@alex_interval]})
      integration = put_alex_calendar(integration, blocks_availability: true)
      assert :ok = SyncCycle.run(integration)

      stub_full_sync(intervals: %{@own => [default_interval()], @alex => []})

      assert {:error,
              {:delegated_mailbox_unreachable, @alex,
               {:empty_feed_with_populated_cache, "busy_only"}}} = SyncCycle.run(integration)

      assert {"alex-cal", "2026-09-03T11:00:00.000000Z"} in busy_rows(integration)
    end

    # A mailbox that keeps refusing must not stop the login's own mailbox
    # syncing: its items are read, the cycle is stamped, and the refusal is
    # still the outcome, for the worker to record.
    test "refusing the login leaves the rest of the cycle to complete", %{
      integration: integration
    } do
      # Alex's folder holds no items, so every item row is the login's own.
      stub_full_sync(
        intervals: %{@own => [default_interval()], @alex => [@alex_interval]},
        find_item: own_folder_only(ExchangeFixtures.find_item_response())
      )

      integration =
        integration
        |> Changeset.change(
          calendar_list: [
            %CalendarEntry{id: "own-cal", name: "Calendar", primary: true, selected: true},
            %CalendarEntry{
              id: "alex-cal",
              name: "Calendar",
              owner_address: @alex,
              selected: true,
              blocks_availability: true
            }
          ]
        )
        |> Repo.update!()

      assert :ok = SyncCycle.run(integration)
      assert [%{summary: "Standup"} = row] = own_items(integration)

      {:ok, %{last_external_sync_at: stamped_at}} = CalendarIntegrationQueries.get(integration.id)

      integration =
        integration
        |> Changeset.change(last_external_sync_at: DateTime.add(stamped_at, -1, :hour))
        |> Repo.update!()

      stub_full_sync(
        intervals: %{@own => [default_interval()], @alex => {:refused, "ErrorNoFreeBusyAccess"}},
        find_item: own_folder_only(ExchangeFixtures.find_item_response()),
        sync_folder_items:
          own_folder_only(
            ExchangeFixtures.sync_folder_items_response([{:update, row.provider_event_id}],
              sync_state: "sync-state-2"
            )
          ),
        get_item: ExchangeFixtures.get_item_response(subject: "Standup, renamed")
      )

      assert {:error, {:delegated_mailbox_unreachable, @alex, :permission}} =
               SyncCycle.run(integration)

      assert [%{summary: "Standup, renamed"}] = own_items(integration)

      # Stamped as a completed cycle: the items and the login's busy time
      # were read; the refused mailbox is the failure the worker records.
      assert {:ok, %{last_external_sync_at: synced_at}} =
               CalendarIntegrationQueries.get(integration.id)

      assert DateTime.compare(synced_at, stamped_at) != :lt
    end

    # An event just written to Alex's calendar is in none of Alex's busy time
    # the cache holds, so it blocks by its own row until a read of Alex's
    # mailbox covers it; the login's own read does not.
    test "refusing the login keeps a stand-in in their calendar blocking", %{
      integration: integration
    } do
      stub_full_sync(intervals: %{@own => [default_interval()], @alex => [@alex_interval]})
      integration = put_alex_calendar(integration, blocks_availability: true)
      assert :ok = SyncCycle.run(integration)

      alex_stand_in = stand_in(integration, "alex-cal")
      own_stand_in = stand_in(integration, "calendar")

      stub_full_sync(
        intervals: %{@own => [default_interval()], @alex => {:refused, "ErrorNoFreeBusyAccess"}}
      )

      assert {:error, {:delegated_mailbox_unreachable, @alex, :permission}} =
               integration |> Repo.reload!() |> SyncCycle.run()

      assert role_of(alex_stand_in) == "both"
      assert role_of(own_stand_in) == "display_only"
    end

    # Its owner withdrawing the login's rights to the folder must not stop the
    # login's own items being read: the full item read goes on past it.
    test "refusing its items keeps their rows and the login's own are read in full", %{
      integration: integration
    } do
      integration = put_own_and_alex_calendars(integration)
      alex_item = item_row(integration, "alex-cal", "Alex's meeting")

      stub_full_sync(
        intervals: %{@own => [default_interval()], @alex => [@alex_interval]},
        find_item: refused_for_alex(ExchangeFixtures.find_item_response(), "FindItem")
      )

      assert {:error, {:delegated_mailbox_unreachable, @alex, :permission}} =
               SyncCycle.run(integration)

      assert [%{summary: "Standup"}] = own_items(integration)
      assert Repo.get!(ProviderCalendarEventSchema, alex_item.id).summary == "Alex's meeting"

      assert {:ok, %{last_external_sync_at: %DateTime{}, last_full_sync_at: %DateTime{}}} =
               CalendarIntegrationQueries.get(integration.id)
    end

    test "refusing its changes keeps their rows and the login's own are read incrementally", %{
      integration: integration
    } do
      integration = put_own_and_alex_calendars(integration)

      stub_full_sync(
        intervals: %{@own => [default_interval()], @alex => [@alex_interval]},
        find_item: own_folder_only(ExchangeFixtures.find_item_response())
      )

      assert :ok = SyncCycle.run(integration)
      assert [row] = own_items(integration)
      alex_item = item_row(integration, "alex-cal", "Alex's meeting")

      stub_full_sync(
        intervals: %{@own => [default_interval()], @alex => [@alex_interval]},
        sync_folder_items:
          refused_for_alex(
            ExchangeFixtures.sync_folder_items_response([{:update, row.provider_event_id}],
              sync_state: "sync-state-2"
            ),
            "SyncFolderItems"
          ),
        get_item: ExchangeFixtures.get_item_response(subject: "Standup, renamed")
      )

      assert {:error, {:delegated_mailbox_unreachable, @alex, :permission}} =
               integration |> Repo.reload!() |> SyncCycle.run()

      assert [%{summary: "Standup, renamed"}] = own_items(integration)
      assert Repo.get!(ProviderCalendarEventSchema, alex_item.id).summary == "Alex's meeting"
    end

    test "switched to show has its busy time dropped, even beside an empty mailbox of the login",
         %{integration: integration} do
      stub_full_sync(intervals: %{@own => [], @alex => [@alex_interval]})
      integration = put_alex_calendar(integration, blocks_availability: true)
      assert :ok = SyncCycle.run(integration)
      assert busy_rows(integration) == [{"alex-cal", "2026-09-03T11:00:00.000000Z"}]

      integration = put_alex_calendar(integration, blocks_availability: false)

      assert :ok = SyncCycle.run(integration)
      assert busy_rows(integration) == []
    end
  end

  defp put_alex_calendar(integration, blocks_availability: blocks?) do
    integration
    |> Changeset.change(
      calendar_list: [
        %CalendarEntry{
          id: "alex-cal",
          name: "Calendar",
          owner_address: "alex@example.com",
          selected: true,
          blocks_availability: blocks?
        }
      ]
    )
    |> Repo.update!()
  end

  defp put_own_and_alex_calendars(integration) do
    integration
    |> Changeset.change(
      calendar_list: [
        %CalendarEntry{id: "own-cal", name: "Calendar", primary: true, selected: true},
        %CalendarEntry{
          id: "alex-cal",
          name: "Calendar",
          owner_address: "alex@example.com",
          selected: true,
          blocks_availability: true
        }
      ]
    )
    |> Repo.update!()
  end

  defp item_row(integration, calendar_id, summary) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: calendar_id,
      provider_event_id: "item-in-#{calendar_id}",
      summary: summary,
      role: "display_only",
      start_at: ~U[2026-09-03 13:00:00.000000Z],
      end_at: ~U[2026-09-03 14:00:00.000000Z]
    )
  end

  # Answers a read of Alex's folder with the server refusing the login, and
  # any other with `response`.
  defp refused_for_alex(response, operation) do
    fn body ->
      if body =~ ~s(Id="alex-cal"),
        do: ExchangeFixtures.failed_response(operation, "ErrorAccessDenied"),
        else: response
    end
  end

  defp stand_in(integration, calendar_id) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: calendar_id,
      role: "both",
      start_at: ~U[2026-09-03 15:00:00.000000Z],
      end_at: ~U[2026-09-03 16:00:00.000000Z],
      updated_at: DateTime.add(DateTime.utc_now(), -1, :minute)
    )
  end

  defp role_of(row), do: Repo.get!(ProviderCalendarEventSchema, row.id).role

  defp own_items(integration),
    do: integration |> grid_rows() |> Enum.filter(&(&1.provider_calendar_id == "own-cal"))

  # Answers an item read of Alex's folder with nothing, and any other with
  # `response`.
  defp own_folder_only(response) do
    fn body ->
      cond do
        not (body =~ ~s(Id="alex-cal")) -> response
        body =~ "<m:FindItem" -> ExchangeFixtures.empty_find_item_response()
        true -> ExchangeFixtures.sync_folder_items_response()
      end
    end
  end

  defp busy_rows(integration) do
    [integration.id]
    |> CalendarEventQueries.list_blocking_for_range(window_start(), window_end())
    |> Enum.filter(&(&1.role == "busy_only"))
    |> Enum.map(&{&1.provider_calendar_id, DateTime.to_iso8601(&1.start_at)})
    |> Enum.sort()
  end

  describe "a refused availability read" do
    setup do
      test_pid = self()

      ReqTest.stub(:tymeslot_http, fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:ews_request, body})
        Conn.resp(conn, 401, "Unauthorized")
      end)

      :ok
    end

    test "is the cycle's outcome, with nothing recorded", %{integration: integration} do
      assert {:error, :unauthorized} = SyncCycle.run(integration)

      assert {:ok, %{needs_reauth: false, sync_error: nil, last_external_sync_at: nil}} =
               CalendarIntegrationQueries.get(integration.id)
    end

    test "stops the cycle before the item read", %{integration: integration} do
      assert {:error, :unauthorized} = SyncCycle.run(integration)

      requests = sent_requests()
      assert requests != []
      assert Enum.all?(requests, &(&1 =~ "<m:GetUserAvailabilityRequest"))
    end
  end

  test "an empty availability read over cached busy time is refused", %{integration: integration} do
    stub_full_sync()
    assert :ok = SyncCycle.run(integration)

    stub_full_sync(intervals: [])

    assert {:error, {:empty_feed_with_populated_cache, "busy_only"}} =
             SyncCycle.run(integration)

    assert rows(integration, "busy_only")
  end

  # The calendar that silently empties: a server answering bare ids would have
  # every item rejected by the normaliser, and a full read of nothing would
  # replace the grid's rows.
  test "items answered without their properties keep the cached grid", %{
    integration: integration
  } do
    stub_full_sync()
    assert :ok = SyncCycle.run(integration)
    assert rows(integration, "display_only")

    stub_full_sync(get_item: ExchangeFixtures.get_item_response(id_only: true))

    assert {:error, :item_properties_missing} = SyncCycle.run(integration)
    assert rows(integration, "display_only")
  end

  describe "one item answered without its properties" do
    setup :capture_scoped_admin_alerts

    test "is skipped and reported, and the rest of the read is cached", %{
      integration: integration
    } do
      stub_full_sync(
        find_item: ExchangeFixtures.find_item_response([{"item-1", "ck-1"}, {"item-2", "ck-2"}]),
        get_item:
          ExchangeFixtures.get_item_batch_response([
            {:ok, id: "item-1", uid: "uid-1"},
            {:ok, id: "item-2", id_only: true}
          ])
      )

      capture_log(fn -> assert :ok = run(integration) end)

      assert Enum.map(grid_rows(integration), & &1.provider_event_id) == ["item-1"]

      assert_received {:send_alert, :invalid_calendar_event, %{count: 1, provider: :exchange}}
    end
  end
end
