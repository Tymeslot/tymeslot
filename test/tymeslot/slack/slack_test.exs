defmodule Tymeslot.SlackTest do
  use Tymeslot.DataCase, async: true

  @moduletag :slack
  @moduletag :integration

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Notifications.Events
  alias Tymeslot.Notifications.EventTypes
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Slack
  alias Tymeslot.Slack.{SlackIntegrationSchema, SlackQueries}
  alias Tymeslot.Test.TelemetryCapture

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      http_client_module: Tymeslot.HTTPClientMock,
      environment: :test
    )

    :ok
  end

  describe "CRUD" do
    test "create_integration/2 inserts an OAuth-mode integration" do
      user = insert(:user)

      assert {:ok, integration} =
               Slack.create_integration(
                 user.id,
                 %{
                   name: "Acme Slack",
                   app_mode: :oauth,
                   bot_token: "xoxb-real",
                   team_id: "T1",
                   channel_id: "C1",
                   events: ["meeting.created"]
                 },
                 recent_auth(user.id)
               )

      assert integration.name == "Acme Slack"
      assert integration.channel_id == "C1"
    end

    test "create_webhook_integration/3 stores an active webhook-URL integration" do
      user = insert(:user)

      assert {:ok, integration} =
               Slack.create_webhook_integration(
                 user.id,
                 %{
                   name: "Team channel",
                   webhook_url: "https://hooks.slack.com/services/TABC123/BABC123/sometoken123",
                   events: ["meeting.created"]
                 },
                 recent_auth(user.id)
               )

      assert integration.app_mode == :webhook_url
      assert integration.is_active == true
    end

    test "create_integration/2 returns :feature_disabled when Slack is off" do
      user = insert(:user)
      with_scoped_config(:tymeslot, slack_notifications_allowed: false)

      assert {:error, :feature_disabled} =
               Slack.create_integration(user.id, %{name: "x"}, recent_auth(user.id))
    end

    test "list_integrations/1 returns the user's integrations" do
      user = insert(:user)
      insert(:slack_integration, user: user)
      assert [_one] = Slack.list_integrations(user.id)
    end

    test "delete_integration/1 removes the record" do
      integration = insert(:slack_integration)
      assert {:ok, _deleted} = Slack.delete_integration(integration)
      assert {:error, :not_found} = Slack.get_integration(integration.id, integration.user_id)
    end
  end

  describe "reenable_integration/1" do
    test "re-enables an auto-disabled integration, clearing disabled fields" do
      integration =
        insert(:slack_integration,
          is_active: false,
          disabled_at: DateTime.utc_now(),
          disabled_reason: "Too many consecutive failures: channel_not_found",
          failure_count: 10
        )

      assert {:ok, reenabled} = Slack.reenable_integration(integration)
      assert reenabled.is_active == true
      assert is_nil(reenabled.disabled_at)
      assert is_nil(reenabled.disabled_reason)
    end

    test "returns {:error, :insufficient_plan} when Features.check_access denies access" do
      with_scoped_config(:tymeslot,
        feature_access_checker: Tymeslot.SlackTest.DenyAccessChecker
      )

      integration =
        insert(:slack_integration,
          is_active: false,
          disabled_at: DateTime.utc_now(),
          disabled_reason: "failures"
        )

      assert {:error, :insufficient_plan} = Slack.reenable_integration(integration)

      # Integration must remain unchanged
      assert {:ok, unchanged} = Slack.get_integration(integration.id, integration.user_id)
      assert unchanged.is_active == false
      assert %DateTime{} = unchanged.disabled_at
    end
  end

  describe "toggle_integration/1" do
    test "toggles active to paused" do
      integration = insert(:slack_integration, is_active: true)
      assert {:ok, toggled} = Slack.toggle_integration(integration)
      refute toggled.is_active
    end

    test "rejects pending_oauth integrations" do
      integration = insert(:slack_integration, app_mode: :oauth, channel_id: nil)
      assert {:error, :invalid_state} = Slack.toggle_integration(integration)
    end
  end

  describe "complete_oauth/2" do
    test "persists a pending stub from the OAuth install details" do
      user = insert(:user)

      assert {:ok, stub} =
               Slack.complete_oauth(user.id, %{
                 bot_token: "xoxb-new",
                 team_id: "T1",
                 team_name: "Acme",
                 authed_user_id: "U7",
                 scope: "chat:write"
               })

      assert SlackIntegrationSchema.status(stub) == :pending_oauth
      assert SlackIntegrationSchema.bot_token(stub) == "xoxb-new"
      assert stub.user_id == user.id
      assert stub.app_mode == :oauth
      assert stub.team_id == "T1"
      assert stub.authed_user_id == "U7"
      assert stub.scope == "chat:write"
    end

    test "names the stub after the workspace and subscribes it to every event" do
      user = insert(:user)

      assert {:ok, stub} =
               Slack.complete_oauth(user.id, %{
                 bot_token: "xoxb-new",
                 team_id: "T1",
                 team_name: "Acme"
               })

      assert stub.name == "Acme"

      assert Enum.sort(stub.events) == Enum.sort(EventTypes.all())
    end

    test "falls back to a generic name when Slack returns no workspace name" do
      user = insert(:user)

      assert {:ok, stub} =
               Slack.complete_oauth(user.id, %{
                 bot_token: "xoxb-new",
                 team_id: "T1",
                 team_name: nil
               })

      assert stub.name == "Slack"
    end

    test "returns :feature_disabled when Slack is off" do
      user = insert(:user)
      with_scoped_config(:tymeslot, slack_notifications_allowed: false)

      assert {:error, :feature_disabled} =
               Slack.complete_oauth(user.id, %{bot_token: "t", team_id: "T", team_name: "x"})
    end

    test "removes stale pending OAuth stubs for the same user before inserting" do
      user = insert(:user)

      insert(:slack_integration,
        user: user,
        app_mode: :oauth,
        channel_id: nil,
        bot_token_encrypted: Encryption.encrypt("xoxb-old-1"),
        name: "Stale 1"
      )

      insert(:slack_integration,
        user: user,
        app_mode: :oauth,
        channel_id: nil,
        bot_token_encrypted: Encryption.encrypt("xoxb-old-2"),
        name: "Stale 2"
      )

      assert {:ok, latest} =
               Slack.complete_oauth(user.id, %{
                 bot_token: "xoxb-new",
                 team_id: "T1",
                 team_name: "Latest"
               })

      remaining = Slack.list_integrations(user.id)

      assert Enum.map(remaining, & &1.id) == [latest.id]
      assert SlackIntegrationSchema.bot_token(latest) == "xoxb-new"
    end
  end

  describe "set_channel/3" do
    test "transitions a pending stub to active" do
      user = insert(:user)

      {:ok, stub} =
        Slack.complete_oauth(user.id, %{bot_token: "xoxb-new", team_id: "T1", team_name: "Acme"})

      attrs = %{channel_id: "C42", channel_name: "#booking"}
      assert {:ok, active} = Slack.set_channel(stub, attrs, recent_auth(user))

      assert SlackIntegrationSchema.status(active) == :active
      assert active.channel_id == "C42"
    end
  end

  describe "channel_changed telemetry" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :automation, :channel_changed]])}
    end

    test "a new webhook-URL integration is connected", %{ref: ref} do
      user = insert(:user)

      assert {:ok, _integration} =
               Slack.create_webhook_integration(
                 user.id,
                 %{
                   name: "Team channel",
                   webhook_url: "https://hooks.slack.com/services/TABC123/BABC123/sometoken123",
                   events: ["meeting.created"]
                 },
                 recent_auth(user.id)
               )

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :connected, reason: :none}}
    end

    test "an installed workspace is connected once its channel is chosen, not before",
         %{ref: ref} do
      user = insert(:user)

      {:ok, stub} =
        Slack.complete_oauth(user.id, %{bot_token: "xoxb-new", team_id: "T1", team_name: "Acme"})

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}

      assert {:ok, _active} =
               Slack.set_channel(
                 stub,
                 %{channel_id: "C42", channel_name: "#booking"},
                 recent_auth(user)
               )

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :connected, reason: :none}}
    end

    test "the owner pausing and resuming is disabled, then connected", %{ref: ref} do
      integration = insert(:slack_integration, is_active: true)

      assert {:ok, paused} = Slack.toggle_integration(integration)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :disabled, reason: :none}}

      assert {:ok, _resumed} = Slack.toggle_integration(paused)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :connected, reason: :none}}
    end

    test "re-enabling an auto-disabled integration is connected", %{ref: ref} do
      integration =
        insert(:slack_integration,
          is_active: false,
          disabled_at: DateTime.utc_now(),
          disabled_reason: "Too many consecutive failures: channel_not_found",
          failure_count: 10
        )

      assert {:ok, _reenabled} = Slack.reenable_integration(integration)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :connected, reason: :none}}
    end

    test "disconnecting is disabled by its owner", %{ref: ref} do
      integration = insert(:slack_integration, app_mode: :oauth, channel_id: "C9")

      assert {:ok, _disconnected} = Slack.disconnect(integration)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :disabled, reason: :none}}
    end

    test "deleting an integration is removed", %{ref: ref} do
      integration = insert(:slack_integration)

      assert {:ok, _deleted} = Slack.delete_integration(integration)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :removed, reason: :none}}
    end

    for {error, kind} <- [
          {"token_revoked", :token_revoked},
          {"account_inactive", :account_inactive},
          {"channel_not_found", :channel_not_found},
          {"webhook_url_revoked", :webhook_url_revoked}
        ] do
      test "Slack refusing with #{error} disables it for that reason", %{ref: ref} do
        integration = insert(:slack_integration)

        assert {:ok, _disabled} = Slack.auto_disable(integration, unquote(error))

        assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                         %{channel: :slack, change: :disabled, reason: unquote(kind)}}
      end
    end

    test "reaching the failure limit disables it for that reason", %{ref: ref} do
      # One below the limit of ten.
      integration = insert(:slack_integration, failure_count: 9)

      assert {:ok, %{is_active: false}} = Slack.record_failure(integration, "internal_error")

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :slack, change: :disabled, reason: :failure_limit}}
    end

    test "a failure below the limit changes nothing", %{ref: ref} do
      integration = insert(:slack_integration, failure_count: 0)

      assert {:ok, %{is_active: true}} = Slack.record_failure(integration, "internal_error")

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end
  end

  describe "list_channels/1" do
    test "paginates conversations.list across cursors" do
      integration = insert(:slack_integration)

      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        body =
          Jason.encode!(%{
            "ok" => true,
            "channels" => [
              %{"id" => "C1", "name" => "general", "is_private" => false}
            ],
            "response_metadata" => %{"next_cursor" => "page2"}
          })

        {:ok, %{status: 200, body: body}}
      end)

      expect(Tymeslot.HTTPClientMock, :get, fn url, _headers, _opts ->
        params = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
        assert params["cursor"] == "page2"

        body =
          Jason.encode!(%{
            "ok" => true,
            "channels" => [
              %{"id" => "C2", "name" => "private-team", "is_private" => true}
            ],
            "response_metadata" => %{"next_cursor" => ""}
          })

        {:ok, %{status: 200, body: body}}
      end)

      assert {:ok, channels} = Slack.list_channels(integration)

      assert channels == [
               %{id: "C1", name: "general", is_private: false},
               %{id: "C2", name: "private-team", is_private: true}
             ]
    end

    test "returns transport error from underlying API" do
      integration = insert(:slack_integration)

      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        {:error, %Mint.TransportError{reason: :timeout}}
      end)

      assert {:error, {:transport_error, _reason}} = Slack.list_channels(integration)
    end
  end

  describe "test_integration/1" do
    test "sends a Block Kit message via the bot token (oauth mode)" do
      integration = insert(:slack_integration, app_mode: :oauth, channel_id: "C9")

      expect(Tymeslot.HTTPClientMock, :post, fn url, _body, _headers, _opts ->
        assert url == "https://slack.com/api/chat.postMessage"
        {:ok, %{status: 200, body: ~s({"ok":true})}}
      end)

      assert :ok = Slack.test_integration(integration)
    end

    test "posts to the webhook URL for webhook_url mode" do
      integration =
        insert(:slack_integration,
          app_mode: :webhook_url,
          channel_id: nil,
          bot_token_encrypted: nil,
          webhook_url_encrypted: Encryption.encrypt("https://hooks.slack.com/services/T/B/abc"),
          webhook_channel_hint: "#general"
        )

      expect(Tymeslot.HTTPClientMock, :post, fn url, _body, _headers, _opts ->
        assert url == "https://hooks.slack.com/services/T/B/abc"
        {:ok, %{status: 200, body: "ok"}}
      end)

      assert :ok = Slack.test_integration(integration)
    end

    test "sends nothing while the plan doesn't include automations" do
      with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.SlackTest.DenyAccessChecker)
      integration = insert(:slack_integration, app_mode: :oauth, channel_id: "C9")
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)

      assert {:error, :insufficient_plan} = Slack.test_integration(integration)
    end
  end

  describe "disconnect/1" do
    # A paused integration can still be disconnected: the owner keeps control
    # of the install whatever their plan.
    test "disconnects while the plan doesn't include automations" do
      with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.SlackTest.DenyAccessChecker)
      integration = insert(:slack_integration, app_mode: :oauth, channel_id: "C9")

      assert {:ok, disconnected} = Slack.disconnect(integration)
      assert is_nil(disconnected.channel_id)
    end
  end

  # `schedule_for_event/3` enqueues SlackWorker jobs. End-to-end coverage of
  # the enqueue path lives in `notifications/channel_fanout_test.exs` and the
  # worker test, keeping the context test focused on inputs the context owns
  # directly.

  describe "slack_enabled?/0 and oauth_mode_available?/0" do
    test "slack_enabled?/0 reflects config" do
      with_scoped_config(:tymeslot, slack_notifications_allowed: true)
      assert Slack.slack_enabled?()

      with_scoped_config(:tymeslot, slack_notifications_allowed: false)
      refute Slack.slack_enabled?()
    end

    test "oauth_mode_available?/0 is false when neither slack_oauth_available nor client_id is set" do
      with_scoped_config(:tymeslot,
        slack_notifications_allowed: true,
        slack_oauth_available: false,
        slack_client_id: nil
      )

      refute Slack.oauth_mode_available?()
    end

    test "oauth_mode_available?/0 is false when only slack_client_id is set" do
      with_scoped_config(:tymeslot,
        slack_notifications_allowed: true,
        slack_oauth_available: false,
        slack_client_id: "xyz"
      )

      refute Slack.oauth_mode_available?()
    end

    test "oauth_mode_available?/0 is false when only slack_oauth_available is set" do
      with_scoped_config(:tymeslot,
        slack_notifications_allowed: true,
        slack_oauth_available: true,
        slack_client_id: nil
      )

      refute Slack.oauth_mode_available?()
    end

    test "oauth_mode_available?/0 is true when both slack_oauth_available and client_id are set" do
      with_scoped_config(:tymeslot,
        slack_notifications_allowed: true,
        slack_oauth_available: true,
        slack_client_id: "xyz"
      )

      assert Slack.oauth_mode_available?()
    end

    test "default_events_for_new_integration/0 matches the schema's valid_events" do
      assert Slack.default_events_for_new_integration() ==
               SlackIntegrationSchema.valid_events()
    end
  end

  describe "translate_error/1" do
    test "maps channel_not_found to private-channel guidance" do
      assert Slack.translate_error({:slack_error, "channel_not_found", %{}}) =~
               "Channel not accessible"
    end

    test "maps token_revoked and account_inactive to reconnect copy" do
      assert Slack.translate_error({:error, {:slack_error, "token_revoked", %{}}}) =~
               "Reconnect"

      assert Slack.translate_error("account_inactive") =~ "Reconnect"
    end

    test "maps not_in_channel and ratelimited to specific copy" do
      assert Slack.translate_error("not_in_channel") =~ "not in this channel"
      assert Slack.translate_error("ratelimited") =~ "rate-limiting"
    end

    test "maps webhook_url_revoked to guidance to generate a new URL" do
      assert Slack.translate_error("webhook_url_revoked") =~ "Generate a new one"
    end

    test "falls back to generic Slack error message for unknown codes" do
      assert Slack.translate_error("bogus_code") == "Slack error: bogus_code"
    end

    test "maps :missing_bot_token to Slack app configuration guidance" do
      assert Slack.translate_error(:missing_bot_token) =~ "bot token app"
    end

    test "maps workspace already connected changeset to a clear message" do
      cs = %Ecto.Changeset{errors: [{:user_id, {"workspace already connected", []}}]}
      assert Slack.translate_error(cs) =~ "already connected"
    end

    test "renders human-readable text for plan/feature atoms instead of leaking them" do
      assert Slack.translate_error(:insufficient_plan) =~ "plan does not include Slack"
      refute Slack.translate_error(:insufficient_plan) =~ ":insufficient_plan"

      assert Slack.translate_error(:feature_disabled) =~ "not enabled on this deployment"
      refute Slack.translate_error(:feature_disabled) =~ ":feature_disabled"

      assert Slack.translate_error(:feature_access_checker_failed) =~ "try again"
    end

    test "explains that the app install is unavailable and points to the webhook flow" do
      assert Slack.translate_error(:oauth_unavailable) =~ "Use a webhook URL instead"
    end

    test "translates messages into the current locale" do
      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        assert Slack.translate_error(:insufficient_plan) =~
                 "Ihr Tarif enthält keine Slack-Benachrichtigungen"

        assert Slack.translate_error("bogus_code") == "Slack-Fehler: bogus_code"
      end)
    end
  end

  describe "end-to-end booking pipeline" do
    @tag :integration
    test "booking a meeting fires a Slack notification" do
      user = insert(:user)

      integration =
        insert(:slack_integration,
          user: user,
          app_mode: :oauth,
          events: ["meeting.created"],
          is_active: true
        )

      meeting = insert(:meeting, organizer_user_id: user.id)

      expect(Tymeslot.HTTPClientMock, :post, fn url, _body, _headers, _opts ->
        assert url == "https://slack.com/api/chat.postMessage"
        {:ok, %{status: 200, body: ~s({"ok":true,"ts":"1234.5678"})}}
      end)

      Events.meeting_created(meeting)

      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :slack_messages)

      assert [delivery] = SlackQueries.list_deliveries(integration.id, [])
      assert delivery.response_status == 200
      assert delivery.delivered_at

      assert {:ok, reloaded} = SlackQueries.get_integration(integration.id)
      assert reloaded.last_triggered_at
    end
  end
end

defmodule Tymeslot.SlackTest.DenyAccessChecker do
  @moduledoc false

  @spec check_access(any(), atom()) :: {:error, :insufficient_plan}
  def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
end
