defmodule Tymeslot.Slack.RecentAuthTest.DenyAccessChecker do
  @moduledoc false

  @spec check_access(any(), atom()) :: {:error, :insufficient_plan}
  def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
end

defmodule Tymeslot.Slack.RecentAuthTest do
  @moduledoc """
  An integration posts every booking's attendee details to Slack, so starting
  the app install, saving a new integration, or pointing one at a new webhook
  URL or channel needs a recent sign-in (`Tymeslot.Auth.RecentAuth`); a
  refusal leaves nothing written and signs no state. Changes that send nothing
  elsewhere need none.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :slack
  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Security.Encryption
  alias Tymeslot.Slack
  alias Tymeslot.Slack.{OAuth, SlackIntegrationSchema}

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true
    )

    :ok
  end

  @webhook_url "https://hooks.slack.com/services/TABC123/BABC123/sometoken123"
  @other_url "https://hooks.slack.com/services/TEVIL99/BEVIL99/othertoken456"

  # A token for a session that signed in an hour ago: still valid, no
  # longer recent.
  defp lapsed_auth(user) do
    token = recent_session_token(user)
    age_sessions(user)
    [session_token: token]
  end

  defp with_oauth_configured do
    with_scoped_config(:tymeslot, slack_oauth_available: true, slack_client_id: "client-id")
  end

  defp webhook_integration(user) do
    insert(:slack_integration,
      user: user,
      app_mode: :webhook_url,
      bot_token_encrypted: nil,
      team_id: nil,
      channel_id: nil,
      webhook_url_encrypted: Encryption.encrypt(@webhook_url)
    )
  end

  test "initiate_oauth/2 hands out the authorize URL, its state signed for the user" do
    with_oauth_configured()
    user = insert(:user)
    user_id = user.id

    assert {:ok, "https://slack.com/oauth/v2/authorize?" <> query} =
             Slack.initiate_oauth(user.id, recent_auth(user))

    params = URI.decode_query(query)
    assert params["client_id"] == "client-id"
    assert params["redirect_uri"] == Slack.oauth_redirect_uri()
    assert {:ok, ^user_id} = OAuth.verify_state(params["state"])
  end

  test "initiate_oauth/2 refuses a lapsed or missing sign-in" do
    with_oauth_configured()
    user = insert(:user)

    for opts <- [lapsed_auth(user), []] do
      assert Slack.initiate_oauth(user.id, opts) == {:error, :reauthentication_required}
    end
  end

  test "initiate_oauth/2 refuses while OAuth is not configured or the plan lacks it" do
    user = insert(:user)

    assert Slack.initiate_oauth(user.id, recent_auth(user)) == {:error, :oauth_unavailable}

    with_oauth_configured()

    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Slack.RecentAuthTest.DenyAccessChecker
    )

    assert Slack.initiate_oauth(user.id, recent_auth(user)) == {:error, :insufficient_plan}
  end

  test "create_webhook_integration/3 refuses a lapsed or missing sign-in and writes nothing" do
    user = insert(:user)
    attrs = %{name: "Team channel", webhook_url: @webhook_url, events: ["meeting.created"]}

    for opts <- [lapsed_auth(user), []] do
      assert Slack.create_webhook_integration(user.id, attrs, opts) ==
               {:error, :reauthentication_required}
    end

    assert Slack.list_integrations(user.id) == []
  end

  test "create_integration/3 refuses a lapsed sign-in and writes nothing" do
    user = insert(:user)

    assert Slack.create_integration(
             user.id,
             %{name: "Acme", app_mode: :oauth, bot_token: "xoxb-x", team_id: "T1"},
             lapsed_auth(user)
           ) == {:error, :reauthentication_required}

    assert Slack.list_integrations(user.id) == []
  end

  test "update_integration/3 refuses a new webhook URL without a recent sign-in" do
    user = insert(:user)
    integration = webhook_integration(user)

    assert Slack.update_integration(integration, %{webhook_url: @other_url}, lapsed_auth(user)) ==
             {:error, :reauthentication_required}

    assert Slack.update_integration(integration, %{"webhook_url" => @other_url}) ==
             {:error, :reauthentication_required}

    stored = Repo.get!(SlackIntegrationSchema, integration.id)
    assert SlackIntegrationSchema.webhook_url(stored) == @webhook_url
  end

  test "update_integration/3 saves a new webhook URL with a recent sign-in" do
    user = insert(:user)
    integration = webhook_integration(user)

    assert {:ok, updated} =
             Slack.update_integration(
               integration,
               %{webhook_url: @other_url},
               recent_auth(user)
             )

    assert SlackIntegrationSchema.webhook_url(updated) == @other_url
  end

  test "renaming, changing the events or resending the same URL needs none" do
    user = insert(:user)
    integration = webhook_integration(user)
    age_sessions(user)

    assert {:ok, updated} =
             Slack.update_integration(integration, %{
               name: "Renamed",
               events: ["meeting.cancelled"],
               webhook_url: @webhook_url
             })

    assert {updated.name, updated.events} == {"Renamed", ["meeting.cancelled"]}
  end

  defp oauth_integration(user, channel_id) do
    insert(:slack_integration,
      user: user,
      app_mode: :oauth,
      bot_token_encrypted: Encryption.encrypt("xoxb-test-token"),
      channel_id: channel_id,
      channel_name: channel_id && "#bookings"
    )
  end

  @other_channel %{channel_id: "C999", channel_name: "#everyone"}

  test "update_integration/3 refuses a new channel without a recent sign-in" do
    user = insert(:user)
    integration = oauth_integration(user, "C123")

    assert Slack.update_integration(integration, @other_channel, lapsed_auth(user)) ==
             {:error, :reauthentication_required}

    assert Slack.update_integration(integration, %{"channel_id" => "C999"}) ==
             {:error, :reauthentication_required}

    assert Repo.reload!(integration).channel_id == "C123"
  end

  test "update_integration/3 saves a new channel with a recent sign-in, the same one with none" do
    user = insert(:user)
    integration = oauth_integration(user, "C123")

    assert {:ok, %{channel_id: "C999"} = moved} =
             Slack.update_integration(integration, @other_channel, recent_auth(user))

    age_sessions(user)

    assert {:ok, %{channel_id: "C999", name: "Renamed"}} =
             Slack.update_integration(moved, %{channel_id: "C999", name: "Renamed"})
  end

  test "set_channel/3 refuses a channel without a recent sign-in" do
    user = insert(:user)
    pending = oauth_integration(user, nil)

    assert Slack.set_channel(pending, @other_channel, lapsed_auth(user)) ==
             {:error, :reauthentication_required}

    assert Slack.set_channel(pending, @other_channel) == {:error, :reauthentication_required}
    assert Repo.reload!(pending).channel_id == nil
  end

  test "set_channel/3 sets a channel with a recent sign-in, the same one again with none" do
    user = insert(:user)
    pending = oauth_integration(user, nil)

    assert {:ok, %{channel_id: "C999"} = active} =
             Slack.set_channel(pending, @other_channel, recent_auth(user))

    age_sessions(user)
    assert {:ok, %{channel_id: "C999"}} = Slack.set_channel(active, @other_channel)
  end

  test "toggling, disconnecting and deleting need none" do
    user = insert(:user)
    integration = insert(:slack_integration, user: user, is_active: true)
    age_sessions(user)

    assert {:ok, %{is_active: false} = toggled} = Slack.set_integration_active(integration, false)
    assert {:ok, %{channel_id: nil} = disconnected} = Slack.disconnect(toggled)
    assert {:ok, _deleted} = Slack.delete_integration(disconnected)
    assert Slack.list_integrations(user.id) == []
  end
end
