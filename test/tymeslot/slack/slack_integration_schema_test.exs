defmodule Tymeslot.Slack.SlackIntegrationSchemaTest do
  use Tymeslot.DataCase, async: true

  @moduletag :schema
  @moduletag :slack

  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Repo
  alias Tymeslot.Slack.SlackIntegrationSchema

  @valid_oauth_attrs %{
    # set in setup
    user_id: nil,
    name: "My Workspace",
    app_mode: :oauth,
    bot_token: "xoxb-fake-token",
    team_id: "T123",
    team_name: "Acme",
    channel_id: "C456",
    channel_name: "#bookings",
    events: ["meeting.created", "meeting.cancelled"]
  }

  @valid_webhook_attrs %{
    user_id: nil,
    name: "Slack via webhook",
    app_mode: :webhook_url,
    webhook_url: "https://hooks.slack.com/services/T1/B2/abc123",
    events: ["meeting.created"]
  }

  setup do
    user = insert(:user)
    {:ok, user: user}
  end

  describe "create_changeset/1 — mode" do
    test "rejects a mode outside oauth and webhook_url", %{user: user} do
      cs =
        SlackIntegrationSchema.create_changeset(%{
          @valid_webhook_attrs
          | user_id: user.id,
            app_mode: "email"
        })

      assert "is invalid" in errors_on(cs).app_mode
    end
  end

  describe "changeset/2 — OAuth mode" do
    test "valid attrs produce a valid changeset", %{user: user} do
      attrs = %{@valid_oauth_attrs | user_id: user.id}
      cs = SlackIntegrationSchema.create_changeset(attrs)
      assert cs.valid?
    end

    test "encrypts bot_token", %{user: user} do
      attrs = %{@valid_oauth_attrs | user_id: user.id}
      cs = SlackIntegrationSchema.create_changeset(attrs)
      assert {:ok, integration} = Repo.insert(cs)
      refute integration.bot_token_encrypted == "xoxb-fake-token"
      assert SlackIntegrationSchema.bot_token(integration) == "xoxb-fake-token"
    end

    test "requires bot_token and channel_id in oauth mode", %{user: user} do
      attrs = Map.drop(%{@valid_oauth_attrs | user_id: user.id}, [:bot_token, :channel_id])
      cs = SlackIntegrationSchema.create_changeset(attrs)
      refute cs.valid?
      errors = errors_on(cs)
      assert "can't be blank" in errors.bot_token
      assert "can't be blank" in errors.channel_id
    end
  end

  describe "changeset/2 — webhook_url mode" do
    test "valid attrs produce a valid changeset", %{user: user} do
      attrs = %{@valid_webhook_attrs | user_id: user.id}
      cs = SlackIntegrationSchema.create_changeset(attrs)
      assert cs.valid?
    end

    test "encrypts webhook_url", %{user: user} do
      attrs = %{@valid_webhook_attrs | user_id: user.id}

      {:ok, integration} =
        attrs
        |> SlackIntegrationSchema.create_changeset()
        |> Repo.insert()

      refute integration.webhook_url_encrypted == attrs.webhook_url
      assert SlackIntegrationSchema.webhook_url(integration) == attrs.webhook_url
    end

    test "rejects malformed webhook URLs", %{user: user} do
      attrs = %{
        @valid_webhook_attrs
        | user_id: user.id,
          webhook_url: "http://example.com/foo"
      }

      cs = SlackIntegrationSchema.create_changeset(attrs)
      refute cs.valid?
      assert %{webhook_url: [msg]} = errors_on(cs)
      assert msg =~ "must be a Slack webhook URL"
    end
  end

  describe "user_changeset/2" do
    test "never reassigns the owner or writes delivery bookkeeping", %{user: user} do
      integration = insert(:slack_integration, user: user)
      other = insert(:user)

      {:ok, updated} =
        integration
        |> SlackIntegrationSchema.user_changeset(%{
          name: "Renamed",
          user_id: other.id,
          app_mode: :oauth,
          is_active: false,
          failure_count: 9,
          disabled_at: DateTime.utc_now(),
          disabled_reason: "forged"
        })
        |> Repo.update()

      assert updated.name == "Renamed"
      assert updated.user_id == user.id
      assert updated.app_mode == integration.app_mode
      assert updated.is_active
      assert updated.failure_count == 0
      assert is_nil(updated.disabled_at)
      assert is_nil(updated.disabled_reason)
    end
  end

  describe "status/1" do
    test "returns :pending_oauth when oauth mode lacks channel_id", %{user: user} do
      attrs = Map.drop(%{@valid_oauth_attrs | user_id: user.id}, [:channel_id])
      integration = build_struct(attrs)
      assert SlackIntegrationSchema.status(integration) == :pending_oauth
    end

    test "returns :auto_disabled when disabled_at is set", %{user: user} do
      attrs = %{@valid_oauth_attrs | user_id: user.id}
      integration = Map.put(build_struct(attrs), :disabled_at, DateTime.utc_now())
      assert SlackIntegrationSchema.status(integration) == :auto_disabled
    end

    test "returns :paused when is_active is false", %{user: user} do
      attrs = %{@valid_oauth_attrs | user_id: user.id}
      integration = Map.put(build_struct(attrs), :is_active, false)
      assert SlackIntegrationSchema.status(integration) == :paused
    end

    test "returns :active when everything is set and enabled", %{user: user} do
      attrs = %{@valid_oauth_attrs | user_id: user.id}
      integration = build_struct(attrs)
      assert SlackIntegrationSchema.status(integration) == :active
    end
  end

  describe "subscribed_to?/2" do
    test "true when event is in the events list", %{user: user} do
      attrs = %{@valid_oauth_attrs | user_id: user.id}
      integration = build_struct(attrs)
      assert SlackIntegrationSchema.subscribed_to?(integration, "meeting.created")
      refute SlackIntegrationSchema.subscribed_to?(integration, "meeting.rescheduled")
    end
  end

  describe "oauth_init_changeset/2" do
    test "accepts attrs without channel_id and encrypts the bot_token", %{user: user} do
      attrs = %{
        user_id: user.id,
        name: "My Workspace",
        app_mode: :oauth,
        bot_token: "xoxb-init-token",
        team_id: "T123",
        team_name: "Acme",
        authed_user_id: "U7",
        scope: "chat:write,channels:read",
        events: ["meeting.created"]
      }

      cs = SlackIntegrationSchema.oauth_init_changeset(%SlackIntegrationSchema{}, attrs)
      assert cs.valid?

      assert {:ok, integration} = Repo.insert(cs)
      assert is_nil(integration.channel_id)
      refute integration.bot_token_encrypted == "xoxb-init-token"
      assert SlackIntegrationSchema.bot_token(integration) == "xoxb-init-token"
    end

    test "requires user_id, name, app_mode, bot_token, team_id" do
      cs = SlackIntegrationSchema.oauth_init_changeset(%SlackIntegrationSchema{}, %{})
      refute cs.valid?
      errors = errors_on(cs)
      assert "can't be blank" in errors.user_id
      assert "can't be blank" in errors.name
      assert "can't be blank" in errors.app_mode
      assert "can't be blank" in errors.bot_token
      assert "can't be blank" in errors.team_id
    end

    test "status/1 returns :pending_oauth for an oauth-mode record without channel_id", %{
      user: user
    } do
      attrs = %{
        user_id: user.id,
        name: "Pending",
        app_mode: :oauth,
        bot_token: "xoxb-pending",
        team_id: "T999",
        events: ["meeting.created"]
      }

      integration =
        %SlackIntegrationSchema{}
        |> SlackIntegrationSchema.oauth_init_changeset(attrs)
        |> Changeset.apply_changes()

      assert SlackIntegrationSchema.status(integration) == :pending_oauth
    end
  end

  describe "set_channel_changeset/2" do
    test "transitions a pending integration to active by setting channel_id", %{user: user} do
      pending_attrs = %{
        user_id: user.id,
        name: "Pending",
        app_mode: :oauth,
        bot_token: "xoxb-pending",
        team_id: "T1",
        events: ["meeting.created"]
      }

      {:ok, pending} =
        %SlackIntegrationSchema{}
        |> SlackIntegrationSchema.oauth_init_changeset(pending_attrs)
        |> Repo.insert()

      assert SlackIntegrationSchema.status(pending) == :pending_oauth

      cs =
        SlackIntegrationSchema.set_channel_changeset(pending, %{
          channel_id: "C42",
          channel_name: "#bookings"
        })

      assert cs.valid?
      assert {:ok, updated} = Repo.update(cs)
      assert updated.channel_id == "C42"
      assert updated.channel_name == "#bookings"
      assert SlackIntegrationSchema.status(updated) == :active
    end

    test "requires channel_id", %{user: user} do
      pending = build_pending(user)

      cs = SlackIntegrationSchema.set_channel_changeset(pending, %{})
      refute cs.valid?
      assert "can't be blank" in errors_on(cs).channel_id
    end

    test "re-activates a previously paused integration", %{user: user} do
      # Simulate an integration that was paused (is_active: false, no disabled_at)
      pending_attrs = %{
        user_id: user.id,
        name: "Paused",
        app_mode: :oauth,
        bot_token: "xoxb-paused",
        team_id: "T1",
        events: ["meeting.created"]
      }

      {:ok, paused} =
        %SlackIntegrationSchema{}
        |> SlackIntegrationSchema.oauth_init_changeset(pending_attrs)
        |> Repo.insert()

      # Manually mark as paused via direct DB update to simulate prior pause
      import Ecto.Changeset, only: [change: 2]

      {:ok, paused} =
        Repo.update(change(paused, [is_active: false] ++ one_failure_from_switch_off()))

      # is_active: false takes priority in status/1 over the pending_oauth check
      assert SlackIntegrationSchema.status(paused) == :paused

      cs =
        SlackIntegrationSchema.set_channel_changeset(paused, %{
          channel_id: "C99",
          channel_name: "#re-enabled"
        })

      assert cs.valid?
      {:ok, updated} = Repo.update(cs)
      assert updated.is_active == true
      assert is_nil(updated.disabled_at)
      assert is_nil(updated.disabled_reason)
      assert %{failure_count: 0, failing_since: nil} = updated
      assert SlackIntegrationSchema.status(updated) == :active
    end
  end

  defp build_struct(attrs) do
    attrs
    |> SlackIntegrationSchema.create_changeset()
    |> Changeset.apply_changes()
  end

  defp build_pending(user) do
    %SlackIntegrationSchema{}
    |> SlackIntegrationSchema.oauth_init_changeset(%{
      user_id: user.id,
      name: "Pending",
      app_mode: :oauth,
      bot_token: "xoxb-pending",
      team_id: "T1",
      events: ["meeting.created"]
    })
    |> Changeset.apply_changes()
  end
end
