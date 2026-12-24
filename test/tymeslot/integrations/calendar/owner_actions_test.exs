defmodule Tymeslot.Integrations.Calendar.OwnerActionsTest do
  @moduledoc """
  An organiser's changes to their own calendars are scoped and metered in the
  context itself: another user's integration id is not found, and every
  change draws on the owner's budget whoever calls it.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integrations

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.CalDAVDiscoveryStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.SyncCalDavCalendarWorker
  alias Tymeslot.Workers.SyncDebugCalendarWorker
  alias Tymeslot.Workers.SyncExchangeCalendarWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  defp insert_subscription(user, attrs \\ []) do
    insert(
      :calendar_integration,
      Keyword.merge(
        [
          user: user,
          provider: "ics_url",
          base_url: "https://feeds.example.com",
          username_encrypted: nil,
          password_encrypted: nil,
          subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/feed.ics")
        ],
        attrs
      )
    )
  end

  defp stub_exchange_discovery do
    stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
      {:ok,
       %Req.Response{
         status: 200,
         body:
           ExchangeFixtures.discovery_response(body, ExchangeFixtures.find_folder_response(), %{})
       }}
    end)
  end

  defp exhaust_write_budget(user_id), do: exhaust(:integration_write, user_id)

  defp exhaust(limit, user_id) do
    fn -> RateLimiter.check(limit, user_id) end
    |> Stream.repeatedly()
    |> Enum.find(&match?({:error, :rate_limited, _message}, &1))
  end

  defp budget_left(limit, user_id) do
    fn -> RateLimiter.check(limit, user_id) end
    |> Stream.repeatedly()
    |> Enum.take_while(&(&1 == :ok))
    |> length()
  end

  describe "another user's integration" do
    setup do
      owner = insert(:user)
      intruder = insert(:user)

      integration =
        insert(:calendar_integration,
          user: owner,
          provider: "caldav",
          name: "Owner's",
          colour: nil,
          calendar_list: [%{"id" => "/cal/a/", "path" => "/cal/a/", "selected" => true}]
        )

      %{intruder: intruder, integration: integration}
    end

    test "cannot be switched off", %{intruder: intruder, integration: integration} do
      assert {:error, :not_found} =
               Calendar.set_integration_active(intruder.id, integration.id, false)

      assert Repo.reload!(integration).is_active
    end

    test "cannot be renamed", %{intruder: intruder, integration: integration} do
      assert {:error, :not_found} =
               Calendar.rename_integration(intruder.id, integration.id, "Mine now", %{})

      assert Repo.reload!(integration).name == "Owner's"
    end

    test "cannot be recoloured", %{intruder: intruder, integration: integration} do
      assert {:error, :not_found} =
               Calendar.set_integration_colour(intruder.id, integration.id, "grape")

      assert Repo.reload!(integration).colour == nil
    end

    test "cannot have its calendars unticked", %{intruder: intruder, integration: integration} do
      assert {:error, :not_found} =
               Calendar.set_calendar_state(intruder.id, integration.id, "/cal/a/", :off)

      assert [%{selected: true}] = Repo.reload!(integration).calendar_list
    end

    test "cannot be deleted", %{intruder: intruder, integration: integration} do
      assert {:error, :not_found} =
               Calendar.delete_with_primary_reassignment_and_invalidate(
                 intruder.id,
                 integration.id
               )

      assert Repo.get(CalendarIntegrationSchema, integration.id)
    end
  end

  describe "the owner's write budget" do
    test "is not charged by asking for the state a calendar is in already" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, provider: "caldav")
      stored = Repo.reload!(integration)

      assert {:ok, %{is_active: true}} =
               Calendar.set_integration_active(user.id, integration.id, true)

      assert Repo.reload!(integration) == stored
      assert budget_left(:integration_write, user.id) == 30
    end

    test "is charged by a change made through the context" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      assert {:error, :rate_limited, _message} = exhaust_write_budget(user.id)

      assert {:error, {:rate_limited, message}} =
               Calendar.set_integration_active(user.id, integration.id, false)

      assert byte_size(message) > 0
      assert Repo.reload!(integration).is_active
    end

    test "draws one write for each change" do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      {:ok, _toggled} = Calendar.set_integration_active(user.id, integration.id, false)

      assert budget_left(:integration_write, user.id) == 29
    end
  end

  describe "the owner's selection budget" do
    setup do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          calendar_list: [
            %{"id" => "/cal/a/", "path" => "/cal/a/", "selected" => true},
            %{"id" => "/cal/b/", "path" => "/cal/b/", "selected" => true}
          ]
        )

      %{user: user, integration: integration}
    end

    # Choosing which calendars block, one at a time, is how a connection is
    # set up: it must not spend the budgets that creating a connection or
    # calling the provider draw on.
    test "lets a connection's calendars be set one by one without touching the other budgets",
         %{user: user, integration: integration} do
      for _round <- 1..10, state <- [:show, :block] do
        assert {:ok, _updated} =
                 Calendar.set_calendar_state(user.id, integration.id, "/cal/b/", state)
      end

      assert {:ok, _updated} =
               Calendar.set_calendar_blocking(user.id, integration.id, "/cal/b/", false)

      assert budget_left(:integration_write, user.id) == 30
      assert budget_left(:calendar_refresh, user.id) == 10
    end

    test "is not spent by a spent write or refresh budget", %{
      user: user,
      integration: integration
    } do
      exhaust_write_budget(user.id)
      exhaust(:calendar_refresh, user.id)

      assert {:ok, _updated} =
               Calendar.set_calendar_state(user.id, integration.id, "/cal/b/", :show)
    end

    test "refuses a change once spent", %{user: user, integration: integration} do
      exhaust(:calendar_selection, user.id)

      assert {:error, {:rate_limited, _message}} =
               Calendar.set_calendar_state(user.id, integration.id, "/cal/b/", :off)

      assert [%{selected: true}, %{selected: true}] = Repo.reload!(integration).calendar_list
    end
  end

  describe "making another person's Exchange mailbox block" do
    setup do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "exchange",
          default_booking_calendar_id: "main",
          calendar_list: [
            %{id: "main", name: "Calendar", primary: true, selected: true},
            %{id: "alex-cal", name: "Calendar", owner_address: "alex@example.com"}
          ]
        )

      %{user: user, integration: integration}
    end

    # It asks for a sync of that mailbox, a call to its server.
    test "draws on the refresh budget as well", %{user: user, integration: integration} do
      for state <- [:block, :show, :off] do
        assert {:ok, _updated} =
                 Calendar.set_calendar_state(user.id, integration.id, "alex-cal", state)
      end

      # Only the change that made it block asked for a sync.
      assert budget_left(:calendar_refresh, user.id) == 9
    end

    test "is refused, and nothing is written, once the refresh budget is spent",
         %{user: user, integration: integration} do
      exhaust(:calendar_refresh, user.id)

      assert {:error, {:rate_limited, _message}} =
               Calendar.set_calendar_state(user.id, integration.id, "alex-cal", :block)

      assert [_main, %{selected: false}] = Repo.reload!(integration).calendar_list
      refute_enqueued(worker: SyncExchangeCalendarWorker)

      assert {:ok, _updated} =
               Calendar.set_calendar_state(user.id, integration.id, "alex-cal", :show)
    end
  end

  describe "refresh_all_integrations/1" do
    test "refreshes each active integration of the user once, by name" do
      user = insert(:user)
      active = insert_subscription(user, name: "Team feed")
      _paused = insert_subscription(user, name: "Paused feed", is_active: false)
      _foreign = insert_subscription(insert(:user), name: "Someone else's feed")

      assert {:ok, [{"Team feed", :ok}]} = Calendar.refresh_all_integrations(user.id)

      assert [job] = all_enqueued(worker: SyncIcsCalendarWorker)
      assert job.args["calendar_integration_id"] == active.id
    end

    test "syncs a provider with nothing to discover instead of rediscovering it" do
      user = insert(:user)
      debug = insert(:calendar_integration, user: user, provider: "debug", name: "Debug")
      feed = insert_subscription(user, name: "Team feed")

      assert {:ok, results} = Calendar.refresh_all_integrations(user.id)
      assert Enum.sort(results) == [{"Debug", :ok}, {"Team feed", :ok}]

      assert_enqueued(
        worker: SyncDebugCalendarWorker,
        args: %{"calendar_integration_id" => debug.id}
      )

      assert_enqueued(
        worker: SyncIcsCalendarWorker,
        args: %{"calendar_integration_id" => feed.id}
      )
    end

    # Refreshing lists the calendars again and brings their events up to
    # date: an owner who refreshes expects both.
    test "syncs the events of a provider it rediscovers the calendars of" do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
      with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)

      CalDAVDiscoveryStub.stub("alice:secret", "/principals/alice/", "/calendars/alice/", [
        {"/calendars/alice/default/", "Default"}
      ])

      stub(GoogleCalendarAPIMock, :list_calendars, fn _integration ->
        {:ok, [%{"id" => "primary", "summary" => "Primary", "primary" => true}]}
      end)

      user = insert(:user)
      base_url = "http://localhost:65433"

      caldav =
        insert(:calendar_integration,
          user: user,
          name: "CalDAV",
          provider: "caldav",
          base_url: base_url,
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("secret"),
          calendar_paths: ["/calendars/alice/default/"]
        )

      google = insert(:calendar_integration, user: user, name: "Google", provider: "google")

      assert {:ok, results} = Calendar.refresh_all_integrations(user.id)
      assert Enum.sort(results) == [{"CalDAV", :ok}, {"Google", :ok}]

      assert_enqueued(
        worker: SyncCalDavCalendarWorker,
        args: %{"calendar_integration_id" => caldav.id}
      )

      assert_enqueued(
        worker: SyncGoogleCalendarWorker,
        args: %{"calendar_integration_id" => google.id}
      )
    end

    test "syncs the events of an Exchange login it rediscovers the calendars of" do
      stub_exchange_discovery()
      user = insert(:user)

      exchange =
        insert(:calendar_integration,
          user: user,
          name: "Exchange",
          provider: "exchange",
          base_url: "https://mail.example.com/EWS/Exchange.asmx",
          provider_account_email: "sam@example.com"
        )

      assert {:ok, [{"Exchange", :ok}]} = Calendar.refresh_all_integrations(user.id)

      assert [%{id: "cal-1"}] = Repo.reload!(exchange).calendar_list

      assert_enqueued(
        worker: SyncExchangeCalendarWorker,
        args: %{"calendar_integration_id" => exchange.id}
      )
    end

    # The calendar list is stored before the sync is asked for, and the
    # scheduled sweep catches the events up, so the owner is not told the
    # refresh failed.
    test "counts a rediscovery as done when its sync cannot be requested" do
      stub_exchange_discovery()
      JobRefusal.refuse_inserts(JobRefusal.worker(SyncExchangeCalendarWorker))
      user = insert(:user)

      exchange =
        insert(:calendar_integration,
          user: user,
          name: "Exchange",
          provider: "exchange",
          base_url: "https://mail.example.com/EWS/Exchange.asmx",
          provider_account_email: "sam@example.com"
        )

      assert {:ok, [{"Exchange", :ok}]} = Calendar.refresh_all_integrations(user.id)
      assert [%{id: "cal-1"}] = Repo.reload!(exchange).calendar_list
      refute_enqueued(worker: SyncExchangeCalendarWorker)
    end

    test "is refused once the refresh budget is spent" do
      user = insert(:user)
      insert_subscription(user)

      exhaust(:calendar_refresh, user.id)

      assert {:error, {:rate_limited, _message}} = Calendar.refresh_all_integrations(user.id)
      assert all_enqueued(worker: SyncIcsCalendarWorker) == []
    end
  end
end
