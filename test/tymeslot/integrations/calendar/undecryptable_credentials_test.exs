defmodule Tymeslot.Integrations.Calendar.UndecryptableCredentialsTest do
  @moduledoc """
  One calendar integration whose stored credentials no longer decrypt (a
  changed key, a corrupt row) must stay that integration's problem: it is
  flagged for reconnection, and it never takes down the owner's availability,
  their dashboard, or the background sweeps that serve every other user.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Dashboard.DashboardContext
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CallbackPersistence
  alias Tymeslot.Integrations.Calendar.Deletion
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.OAuth
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.FallbackSyncSweepWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  @moduletag :capture_log

  setup :verify_on_exit!

  # Random bytes stand in for ciphertext whose key is genuinely gone.
  defp insert_undecryptable(attrs) do
    insert(
      :calendar_integration,
      Keyword.merge(
        [
          username_encrypted: :crypto.strong_rand_bytes(40),
          password_encrypted: :crypto.strong_rand_bytes(40)
        ],
        attrs
      )
    )
  end

  # A subscribed feed is read from its cached events, so it is a calendar
  # that reads successfully without any provider HTTP.
  defp insert_readable_feed(user) do
    insert(:calendar_integration,
      user: user,
      provider: "ics_url",
      base_url: "https://feeds.example.com",
      username_encrypted: nil,
      password_encrypted: nil,
      subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/team.ics"),
      is_active: true
    )
  end

  defp reload(integration), do: Repo.get!(CalendarIntegrationSchema, integration.id)

  describe "the owner's active calendars" do
    test "lists the readable ones decrypted and flags the unreadable one for reconnection" do
      user = insert(:user)
      healthy = insert(:calendar_integration, user: user, name: "A healthy")
      stale = insert_undecryptable(user: user, name: "B stale")

      assert [listed] = Management.list_active_calendar_integrations(user.id)
      assert listed.id == healthy.id
      assert listed.password == "password123"

      assert %{needs_reauth: true, sync_error: sync_error} = reload(stale)
      assert sync_error == ReauthHandling.reauth_error_message(:credentials_undecryptable)
      refute reload(healthy).needs_reauth
    end
  end

  describe "availability" do
    test "fails closed instead of crashing when a calendar cannot be read" do
      user = insert(:user)
      stale = insert_undecryptable(user: user)
      today = Date.utc_today()

      assert {:error, :all_calendars_unavailable} =
               EventFetcher.get_events_for_range_fresh(user.id, today, Date.add(today, 7))

      assert reload(stale).needs_reauth
    end

    test "fails closed when one calendar reads and another cannot be read" do
      user = insert(:user)
      insert_readable_feed(user)
      insert_undecryptable(user: user)
      today = Date.utc_today()

      assert {:error, :some_calendars_unavailable} =
               EventFetcher.get_events_for_range_fresh(user.id, today, Date.add(today, 7))
    end

    test "does not fail when the unreadable integration's calendars all show only" do
      # Its calendar list is stored unencrypted, so the choice is still known.
      user = insert(:user)
      insert_readable_feed(user)

      stale =
        insert_undecryptable(
          user: user,
          calendar_list: [%{id: "/cal/a/", selected: true, blocks_availability: false}]
        )

      today = Date.utc_today()

      assert {:ok, _events} =
               EventFetcher.get_events_for_range_fresh(user.id, today, Date.add(today, 7))

      assert reload(stale).needs_reauth
    end

    test "fails closed when the unreadable integration has nothing selected" do
      # Read as before the blocking choice: Google and Outlook read the
      # primary calendar of such an integration.
      user = insert(:user)
      insert_readable_feed(user)

      insert_undecryptable(
        user: user,
        calendar_list: [%{id: "/cal/a/", selected: false, blocks_availability: false}]
      )

      today = Date.utc_today()

      assert {:error, :some_calendars_unavailable} =
               EventFetcher.get_events_for_range_fresh(user.id, today, Date.add(today, 7))
    end

    test "fails closed when the unreadable integration has a blocking calendar" do
      user = insert(:user)
      insert_readable_feed(user)

      insert_undecryptable(
        user: user,
        calendar_list: [
          %{id: "/cal/a/", selected: true, blocks_availability: false},
          %{id: "/cal/b/", selected: true}
        ]
      )

      today = Date.utc_today()

      assert {:error, :some_calendars_unavailable} =
               EventFetcher.get_events_for_range_fresh(user.id, today, Date.add(today, 7))
    end
  end

  describe "the dashboard" do
    test "the calendar list still shows every integration, the unreadable one included" do
      user = insert(:user)
      healthy = insert(:calendar_integration, user: user, name: "A healthy")
      stale = insert_undecryptable(user: user, name: "B stale")

      assert Enum.sort([healthy.id, stale.id]) ==
               user.id |> Calendar.list_integrations() |> Enum.map(& &1.id) |> Enum.sort()
    end

    # The status never decrypts credentials, so an unreadable integration
    # still counts as connected (it needs reconnecting, which the calendar
    # page says) rather than raising or reading as "connect a calendar".
    test "the sidebar status counts the unreadable integration" do
      user = insert(:user)
      insert_undecryptable(user: user)

      assert %{has_calendar: true} = DashboardContext.get_integration_status(user.id)
    end
  end

  describe "the fallback sync sweep" do
    test "still schedules every other user's calendar" do
      insert_undecryptable(provider: "google")
      healthy = insert(:calendar_integration, provider: "google")

      assert :ok = perform_job(FallbackSyncSweepWorker, %{})

      assert_enqueued(
        worker: SyncGoogleCalendarWorker,
        args: %{"calendar_integration_id" => healthy.id}
      )
    end
  end

  describe "reconnecting an unreadable integration" do
    test "the lookup by account finds the row instead of raising" do
      user = insert(:user)
      stale = insert_undecryptable(user: user, provider: "google", provider_account_id: "acct-1")

      assert {:ok, %{id: id}} =
               CalendarIntegrationQueries.get_by_account_for_user(user.id, "google", "acct-1")

      assert id == stale.id

      assert {:ok, %{id: ^id}} =
               CalendarIntegrationQueries.get_any_by_account_for_user(user.id, "google", "acct-1")

      assert {:ok, %{id: ^id}} =
               CalendarIntegrationQueries.get_by_user_and_provider(user.id, "google")
    end

    test "a CalDAV calendar takes new credentials and is readable again" do
      user = insert(:user)

      stale =
        insert_undecryptable(
          user: user,
          needs_reauth: true,
          calendar_paths: ["/cal/a/"],
          calendar_list: [%{id: "/cal/a/", path: "/cal/a/", selected: true}]
        )

      discover = fn "caldav", url, "alice", "newpass" ->
        {:ok,
         %{
           calendars: [%{"id" => "/cal/a/", "path" => "/cal/a/", "name" => "A"}],
           discovery_credentials: %{url: url, username: "alice", password: "newpass"}
         }}
      end

      params = %{"url" => stale.base_url, "username" => "alice", "password" => "newpass"}
      opts = [discover: discover] ++ recent_auth(user)

      assert {:ok, _reconnected} =
               Reconnection.reconnect_and_resume_for_user(user.id, stale.id, params, opts)

      assert {:ok, %{username: "alice", password: "newpass", needs_reauth: false} = read} =
               Management.get_calendar_integration(stale.id, user.id)

      assert read.calendar_paths == ["/cal/a/"]
    end

    test "Google and Outlook calendars start the provider's consent" do
      user = insert(:user)
      google = insert_undecryptable(user: user, provider: "google")
      outlook = insert_undecryptable(user: user, provider: "outlook")
      outlook_id = outlook.id

      expect(Tymeslot.GoogleOAuthHelperMock, :authorization_url, fn _user_id, _uri, _opts ->
        "https://accounts.google.com/reconnect"
      end)

      expect(Tymeslot.OutlookOAuthHelperMock, :authorization_url, 2, fn _user_id, _uri, opts ->
        assert opts[:integration_id] == outlook_id
        "https://login.microsoftonline.com/reconnect"
      end)

      assert {:ok, "https://accounts.google.com/reconnect"} =
               OAuth.initiate_reconnect(user.id, google.id, recent_auth(user))

      assert {:ok, "https://login.microsoftonline.com/reconnect"} =
               OAuth.initiate_reconnect(user.id, outlook.id, recent_auth(user))

      assert {:ok, "https://login.microsoftonline.com/reconnect"} =
               OAuth.initiate_scope_upgrade(user.id, outlook.id, recent_auth(user))
    end

    test "the consent's new tokens are saved on the calendar it was started for" do
      user = insert(:user)

      stale =
        insert_undecryptable(
          user: user,
          provider: "outlook",
          provider_account_id: "oid-1",
          username_encrypted: nil,
          password_encrypted: nil,
          access_token_encrypted: :crypto.strong_rand_bytes(40),
          refresh_token_encrypted: :crypto.strong_rand_bytes(40),
          oauth_scope: "calendar",
          needs_reauth: true,
          calendar_list: [%{id: "cal1", name: "Primary", selected: true}]
        )

      tokens = %{
        access_token: "new-access",
        refresh_token: "new-refresh",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600, :second),
        scope: "calendar",
        provider_account_id: "oid-1",
        provider_account_email: "owner@example.com"
      }

      assert {:ok, _reconnected} =
               CallbackPersistence.upsert("outlook", user.id, stale.id, tokens)

      assert {:ok, %{access_token: "new-access", refresh_token: "new-refresh"} = read} =
               Management.get_calendar_integration(stale.id, user.id)

      refute read.needs_reauth
    end

    test "is refused for another user's calendar" do
      stale = insert_undecryptable(provider: "outlook")
      stranger = insert(:user)

      assert {:error, :not_found} =
               OAuth.initiate_reconnect(stranger.id, stale.id, recent_auth(stranger))

      assert {:error, :not_found} = Calendar.get_stored_integration(stale.id, stranger.id)

      assert {:error, :not_found} =
               Deletion.delete_with_primary_reassignment(stranger.id, stale.id)

      assert reload(stale)
    end
  end

  describe "disconnecting an unreadable integration" do
    test "removes it and hands the primary role on" do
      user = insert(:user)
      insert(:profile, user: user)
      stale = insert_undecryptable(user: user)
      healthy = insert(:calendar_integration, user: user)
      {:ok, _profile} = ProfileQueries.set_primary_calendar_integration(user.id, stale.id)

      assert {:ok, {:deleted_promoted, promoted_id}} =
               Deletion.delete_with_primary_reassignment(user.id, stale.id)

      assert promoted_id == healthy.id
      assert Repo.get(CalendarIntegrationSchema, stale.id) == nil
    end

    # The provider is never asked (no request is expected of any mock), and
    # the owner is not told to reconnect the calendar they are removing.
    for {provider, push} <- [
          {"google", [google_channel_id: "chan-1", google_channel_resource_id: "res-1"]},
          {"outlook", [graph_subscription_id: "sub-1"]}
        ],
        {token, seconds} <- [{"valid", 3600}, {"expired", -3600}] do
      test "removes a #{provider} calendar with push notifications and a #{token} token" do
        user = insert(:user)

        stale =
          insert_undecryptable(
            [
              user: user,
              provider: unquote(provider),
              access_token_encrypted: :crypto.strong_rand_bytes(40),
              refresh_token_encrypted: :crypto.strong_rand_bytes(40),
              token_expires_at: DateTime.add(DateTime.utc_now(:second), unquote(seconds), :second)
            ] ++ unquote(push)
          )

        assert {:ok, :deleted} = Deletion.delete_with_primary_reassignment(user.id, stale.id)
        assert Repo.get(CalendarIntegrationSchema, stale.id) == nil
        refute_enqueued(worker: EmailWorker)
      end
    end
  end

  describe "changing the settings of an unreadable integration" do
    test "switching it off stops it blocking availability, and it can be switched on again" do
      user = insert(:user)
      insert_readable_feed(user)
      stale = insert_undecryptable(user: user, needs_reauth: true)
      today = Date.utc_today()
      read = fn -> EventFetcher.get_events_for_range_fresh(user.id, today, Date.add(today, 7)) end

      assert {:error, :some_calendars_unavailable} = read.()

      assert {:ok, %{is_active: false}} =
               Calendar.set_integration_active(user.id, stale.id, false)

      assert {:ok, _events} = read.()

      assert {:ok, %{is_active: true}} = Calendar.set_integration_active(user.id, stale.id, true)

      # Switching it on proves nothing about its credentials.
      assert reload(stale).needs_reauth
    end

    test "its name, colour and calendars can be changed, keeping its credentials" do
      user = insert(:user)

      stale =
        insert_undecryptable(
          user: user,
          calendar_paths: ["/cal/a/", "/cal/b/"],
          default_booking_calendar_id: "/cal/a/",
          calendar_list: [
            %{id: "/cal/a/", path: "/cal/a/", selected: true},
            %{id: "/cal/b/", path: "/cal/b/", selected: true}
          ]
        )

      assert {:ok, _updated} = Calendar.rename_integration(user.id, stale.id, "Renamed", %{})
      assert {:ok, _updated} = Calendar.set_integration_colour(user.id, stale.id, "sage")
      assert {:ok, _updated} = Calendar.set_calendar_blocking(user.id, stale.id, "/cal/b/", false)

      # Bookings go to no calendar that awaits reconnection.
      assert {:error, :not_bookable} =
               Calendar.set_default_booking_calendar(user.id, stale.id, "/cal/b/")

      changed = reload(stale)
      assert %{name: "Renamed", colour: "sage", default_booking_calendar_id: "/cal/a/"} = changed

      assert Map.new(changed.calendar_list, &{&1.id, &1.blocks_availability}) ==
               %{"/cal/a/" => true, "/cal/b/" => false}

      assert {changed.username_encrypted, changed.password_encrypted} ==
               {stale.username_encrypted, stale.password_encrypted}
    end

    test "what needs the credentials asks for a reconnect instead" do
      user = insert(:user)
      message = ReauthHandling.reauth_error_message(:credentials_undecryptable)
      caldav = insert_undecryptable(user: user)
      exchange = insert_undecryptable(user: user, provider: "exchange")

      assert {:error, ^message} = Calendar.retry_stuck_changes(user.id, caldav.id)

      assert {:error, ^message} =
               Calendar.update_exchange_delegated_mailboxes(user.id, exchange.id, [
                 "alex@example.com"
               ])

      assert reload(caldav).needs_reauth
      assert reload(exchange).needs_reauth
    end
  end

  describe "testing an unreadable integration" do
    test "says it needs reconnecting, without asking the server, and flags it" do
      user = insert(:user)
      stale = insert_undecryptable(user: user)

      assert {:ok, stored} = Calendar.get_stored_integration(stale.id, user.id)

      assert Calendar.test_connection(stored) ==
               {:error, ReauthHandling.reauth_error_message(:credentials_undecryptable)}

      assert reload(stale).needs_reauth
    end
  end
end
