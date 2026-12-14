defmodule TymeslotWeb.Dashboard.Automation.SlackStateActionsTest do
  @moduledoc """
  Covers the per-card state actions — Test, Disconnect, Reconnect, Re-enable —
  and the OAuth channel-picker save flow. The existing
  `SlackEventHandlersTest` covers form lifecycle, toggle, delete, and OAuth
  deep-link entry; this suite picks up the user actions on already-created
  integrations.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :slack
  @moduletag :live
  @moduletag :integration

  import Mox
  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.TestFixtures
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Plug.HTML
  alias Tymeslot.ConfigTestHelpers
  alias Tymeslot.Onboarding.OnboardingQueries
  alias Tymeslot.RateLimiterTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Slack
  alias Tymeslot.Test.ProcessAccessChecker

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = create_user_fixture()
    {:ok, user} = OnboardingQueries.mark_onboarding_complete(user)

    ConfigTestHelpers.with_scoped_config(:tymeslot,
      slack_notifications_allowed: true,
      slack_oauth_available: true,
      slack_client_id: "test-client-id",
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      dashboard_additional_hooks: [],
      feature_placeholder_components: %{},
      http_client_module: Tymeslot.HTTPClientMock
    )

    stub(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
      {:error, %Mint.TransportError{reason: :timeout}}
    end)

    conn = log_in_user(conn, user)
    {:ok, conn: conn, user: user}
  end

  defp open_slack_tab(view) do
    view |> element("button", "Slack") |> render_click()
    render(view)
  end

  defp webhook_integration(user, attrs \\ %{}) do
    defaults = %{
      user: user,
      app_mode: :webhook_url,
      webhook_url_encrypted:
        Encryption.encrypt("https://hooks.slack.com/services/TABC/BABC/secrettoken"),
      bot_token_encrypted: nil,
      team_id: nil,
      channel_id: nil,
      channel_name: nil,
      is_active: true
    }

    insert(:slack_integration, Map.merge(defaults, attrs))
  end

  # Same channel list for the initial load and the post-validation render.
  defp stub_channel_list do
    stub(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
      body =
        Jason.encode!(%{
          "ok" => true,
          "channels" => [
            %{"id" => "C999", "name" => "team-bookings", "is_private" => false}
          ],
          "response_metadata" => %{"next_cursor" => ""}
        })

      {:ok, %{status: 200, body: body}}
    end)
  end

  defp oauth_integration(user, attrs \\ %{}) do
    defaults = %{
      user: user,
      app_mode: :oauth,
      bot_token_encrypted: Encryption.encrypt("xoxb-test-token"),
      channel_id: "C123",
      channel_name: "#bookings",
      is_active: true
    }

    insert(:slack_integration, Map.merge(defaults, attrs))
  end

  # ---------------------------------------------------------------------------
  # Test connection
  # ---------------------------------------------------------------------------

  # The rendered page escapes apostrophes in the limiter's message.
  describe "Test connection (webhook URL)" do
    test "POSTs to the webhook URL and shows a success flash", %{conn: conn, user: user} do
      _integration = webhook_integration(user)

      expect(Tymeslot.HTTPClientMock, :post, fn url, _body, _headers, _opts ->
        assert url == "https://hooks.slack.com/services/TABC/BABC/secrettoken"
        {:ok, %{status: 200, body: "ok"}}
      end)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Test") |> render_click()

      assert render(view) =~ "Test message sent"
    end

    test "does not flash success when delivery fails", %{conn: conn, user: user} do
      _integration = webhook_integration(user)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 403, body: "invalid_token"}}
      end)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Test") |> render_click()

      refute render(view) =~ "Test message sent"
    end

    @tag :capture_log
    test "flashes the refusal and sends nothing once the test limit is exhausted", %{
      conn: conn,
      user: user
    } do
      _integration = webhook_integration(user)
      message = RateLimiterTestHelpers.exhaust_limit!(:webhook_test, user.id)

      # No `post` expectation: Mox fails the test if the handler tries to deliver.
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Test") |> render_click()

      html = render(view)
      assert html =~ HTML.html_escape(message)
      refute html =~ "Test message sent"
    end
  end

  # ---------------------------------------------------------------------------
  # Disconnect
  # ---------------------------------------------------------------------------

  describe "Disconnect" do
    test "OAuth integration: clears channel and demotes back to pending", %{
      conn: conn,
      user: user
    } do
      integration = oauth_integration(user)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view
      |> element("button[aria-label='Disconnect Slack']")
      |> render_click()

      assert render(view) =~ "Slack channel disconnected"

      {:ok, refreshed} = Slack.get_integration(integration.id, user.id)
      assert refreshed.channel_id == nil
      assert refreshed.channel_name == nil
      # Bot token and workspace metadata are preserved so the user can pick a
      # new channel without redoing OAuth.
      assert refreshed.bot_token_encrypted == integration.bot_token_encrypted
    end

    test "webhook URL integrations cannot be disconnected via the OAuth path", %{
      conn: conn,
      user: user
    } do
      # Webhook URL cards never render the Disconnect button (only OAuth + channel_id
      # combination shows it). Confirm by absence.
      _integration = webhook_integration(user)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      refute html =~ "aria-label=\"Disconnect Slack\""
    end
  end

  # ---------------------------------------------------------------------------
  # Reconnect
  # ---------------------------------------------------------------------------

  describe "Reconnect (pending_oauth)" do
    test "shows Reconnect button on pending OAuth integrations", %{conn: conn, user: user} do
      _integration = oauth_integration(user, %{channel_id: nil, channel_name: nil})

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      assert html =~ "Reconnect"
    end

    test "Reconnect sends the browser to Slack's authorize page", %{conn: conn, user: user} do
      _integration = oauth_integration(user, %{channel_id: nil, channel_name: nil})

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      view |> element("button", "Reconnect") |> render_click()

      assert {"https://slack.com/oauth/v2/authorize?" <> _query, _flash} = assert_redirect(view)
    end

    test "does not show Reconnect on active OAuth integrations", %{conn: conn, user: user} do
      _integration = oauth_integration(user)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      refute html =~ "Reconnect"
    end

    test "does not show Reconnect on webhook URL integrations", %{conn: conn, user: user} do
      _integration = webhook_integration(user)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      refute html =~ "Reconnect"
    end

    test "hides Reconnect on pending integrations when OAuth is unavailable",
         %{conn: conn, user: user} do
      # Without OAuth available, restarting the install flow would 500, so the
      # button must not be offered.
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: false,
        slack_client_id: nil
      )

      _integration = oauth_integration(user, %{channel_id: nil, channel_name: nil})

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      refute html =~ "Reconnect"
    end
  end

  # ---------------------------------------------------------------------------
  # Re-enable
  # ---------------------------------------------------------------------------

  describe "Re-enable" do
    test "transitions an auto-disabled integration back to active", %{conn: conn, user: user} do
      integration =
        webhook_integration(user, %{
          is_active: true,
          disabled_at: DateTime.utc_now(:second)
        })

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Re-enable") |> render_click()

      assert render(view) =~ "Slack integration re-enabled"

      {:ok, refreshed} = Slack.get_integration(integration.id, user.id)
      assert refreshed.disabled_at == nil
    end
  end

  # ---------------------------------------------------------------------------
  # Installing the Slack app
  # ---------------------------------------------------------------------------

  # The button is only drawn while the install is available, so the page
  # mounts that way and the deployment loses it before the click.
  describe "installing the Slack app with a recent sign-in" do
    defp lose_oauth do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: false,
        slack_client_id: nil
      )
    end

    defp lapsed_oauth_integration(user) do
      insert(:slack_integration,
        user: user,
        app_mode: :oauth,
        bot_token_encrypted: Encryption.encrypt("xoxb-test-token"),
        channel_id: nil,
        channel_name: nil
      )
    end

    test "Add to Slack says so when the install is not available on this deployment",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      lose_oauth()

      view |> element("button[phx-click='slack_connect']") |> render_click()
      html = render(view)

      assert html =~ "Slack app install is not available on this deployment"
      refute_redirected(view)
    end

    test "Reconnect says so when the install is not available on this deployment",
         %{conn: conn, user: user} do
      lapsed_oauth_integration(user)
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      lose_oauth()

      view |> element("button", "Reconnect") |> render_click()
      html = render(view)

      assert html =~ "Slack app install is not available on this deployment"
      refute_redirected(view)
    end

    test "Add to Slack names the plan when it lacks Slack, through the shared access message",
         %{conn: conn} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        feature_access_checker: ProcessAccessChecker
      )

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      ProcessAccessChecker.answer({:error, :insufficient_plan})

      view |> element("button[phx-click='slack_connect']") |> render_click()
      html = render(view)

      assert html =~ "Automation is not included in your current plan."
      refute html =~ "Your plan does not include Slack notifications"
      refute_redirected(view)
    end

    test "Reconnect names the plan when it lacks Slack, through the shared access message",
         %{conn: conn, user: user} do
      lapsed_oauth_integration(user)

      ConfigTestHelpers.with_scoped_config(:tymeslot,
        feature_access_checker: ProcessAccessChecker
      )

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      ProcessAccessChecker.answer({:error, :insufficient_plan})

      view |> element("button", "Reconnect") |> render_click()
      html = render(view)

      assert html =~ "Automation is not included in your current plan."
      refute_redirected(view)
    end

    test "shows the refusal in the host's language", %{conn: conn, user: user} do
      user |> Changeset.change(locale: "de") |> Repo.update!()

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      lose_oauth()

      view |> element("button[phx-click='slack_connect']") |> render_click()
      html = render(view)

      assert html =~ "Die Installation der Slack-App ist in dieser Installation nicht verfügbar"
    end
  end

  # ---------------------------------------------------------------------------
  # Automations switched off
  # ---------------------------------------------------------------------------

  # The page mounts with automations allowed; the refusal comes at the click.
  describe "with automations switched off" do
    setup do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        feature_access_checker: ProcessAccessChecker
      )
    end

    test "pausing says the automation is not enabled and leaves the integration active", %{
      conn: conn,
      user: user
    } do
      integration = webhook_integration(user)

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      ProcessAccessChecker.answer({:error, :feature_disabled})

      view |> element("#slack-toggle-#{integration.id}") |> render_click()

      html = render(view)
      assert html =~ "This automation is not enabled on this deployment."
      refute html =~ "Failed to update status"

      {:ok, refreshed} = Slack.get_integration(integration.id, user.id)
      assert refreshed.is_active
    end

    test "re-enabling says the automation is not enabled and leaves the integration disabled", %{
      conn: conn,
      user: user
    } do
      integration = webhook_integration(user, %{disabled_at: DateTime.utc_now(:second)})

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)
      ProcessAccessChecker.answer({:error, :feature_disabled})

      view |> element("button", "Re-enable") |> render_click()

      html = render(view)
      assert html =~ "This automation is not enabled on this deployment."
      refute html =~ "Failed to re-enable"

      {:ok, refreshed} = Slack.get_integration(integration.id, user.id)
      assert %DateTime{} = refreshed.disabled_at
    end
  end

  # ---------------------------------------------------------------------------
  # Edit existing integration
  # ---------------------------------------------------------------------------

  describe "Edit" do
    test "opens the edit form pre-filled and submits a name change", %{
      conn: conn,
      user: user
    } do
      integration = webhook_integration(user, %{name: "Original Name"})

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button[aria-label='Edit']") |> render_click()

      html = render(view)
      assert html =~ "Original Name"

      view
      |> form("#slack-form", %{
        "slack" => %{
          "name" => "Renamed Channel",
          "webhook_url" => "https://hooks.slack.com/services/TABC/BABC/secrettoken",
          "webhook_channel_hint" => "#bookings",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      assert render(view) =~ "Slack integration updated"

      {:ok, refreshed} = Slack.get_integration(integration.id, user.id)
      assert refreshed.name == "Renamed Channel"
    end
  end

  # ---------------------------------------------------------------------------
  # Save channel from OAuth picker
  # ---------------------------------------------------------------------------

  describe "Save channel from OAuth picker" do
    test "promotes a pending OAuth integration to active by setting the channel", %{
      conn: conn,
      user: user
    } do
      pending = oauth_integration(user, %{channel_id: nil, channel_name: nil})

      stub_channel_list()

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")
      _initial_html = render_async(view)

      # First trigger validation so the form_values picks up channel_id, which the
      # hidden channel_name input depends on. Then submit.
      view
      |> form("#slack-form", %{"slack" => %{"events" => ["meeting.created"]}})
      |> render_change(%{"slack" => %{"channel_id" => "C999"}})

      view
      |> form("#slack-form", %{"slack" => %{"events" => ["meeting.created"]}})
      |> render_submit(%{"slack" => %{"channel_id" => "C999"}})

      assert render(view) =~ "Slack channel saved"

      {:ok, refreshed} = Slack.get_integration(pending.id, user.id)
      assert refreshed.channel_id == "C999"
      assert refreshed.channel_name == "team-bookings"
    end

    @tag :capture_log
    test "a channel pick past the write limit flashes the refusal and saves nothing", %{
      conn: conn,
      user: user
    } do
      pending = oauth_integration(user, %{channel_id: nil, channel_name: nil})
      stub_channel_list()
      message = RateLimiterTestHelpers.exhaust_limit!(:webhook_write, user.id)

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")
      _initial_html = render_async(view)

      view
      |> form("#slack-form", %{"slack" => %{"events" => ["meeting.created"]}})
      |> render_change(%{"slack" => %{"channel_id" => "C999"}})

      view
      |> form("#slack-form", %{"slack" => %{"events" => ["meeting.created"]}})
      |> render_submit(%{"slack" => %{"channel_id" => "C999"}})

      assert render(view) =~ HTML.html_escape(message)

      {:ok, refreshed} = Slack.get_integration(pending.id, user.id)
      assert refreshed.channel_id == nil
    end
  end
end
