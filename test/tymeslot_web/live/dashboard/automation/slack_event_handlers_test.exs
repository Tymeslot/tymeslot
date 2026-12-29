defmodule TymeslotWeb.Dashboard.Automation.SlackEventHandlersTest.InsufficientPlanChecker do
  @moduledoc false

  @spec check_access(any(), atom()) :: :ok | {:error, :insufficient_plan}
  def check_access(_user_id, :automations_allowed), do: {:error, :insufficient_plan}
  def check_access(_user_id, _feature), do: :ok
end

defmodule TymeslotWeb.Dashboard.Automation.SlackEventHandlersTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :slack
  @moduletag :live
  @moduletag :integration

  import Mox
  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.TestFixtures
  import Tymeslot.Factory

  alias Tymeslot.ConfigTestHelpers
  alias Tymeslot.Infrastructure.CorrelationId
  alias Tymeslot.Onboarding.OnboardingQueries
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Slack

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = create_user_fixture()
    {:ok, user} = OnboardingQueries.mark_onboarding_complete(user)

    ConfigTestHelpers.with_scoped_config(:tymeslot,
      slack_notifications_allowed: true,
      slack_oauth_available: false,
      slack_client_id: nil,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      dashboard_additional_hooks: [],
      feature_placeholder_components: %{},
      http_client_module: Tymeslot.HTTPClientMock
    )

    # Safe fallback for Slack `conversations.list` so the channel-picker form's
    # `start_async` does not raise `Mox.UnexpectedCallError` in tests that
    # don't care about channel loading. Tests that do care override with
    # `expect/4`.
    stub(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
      {:error, %Mint.TransportError{reason: :timeout}}
    end)

    conn = log_in_user(conn, user)
    {:ok, conn: conn, user: user}
  end

  # Navigates to /dashboard/automation and switches to the Slack tab.
  defp open_slack_tab(view) do
    view |> element("button", "Slack") |> render_click()
    render(view)
  end

  # ---------------------------------------------------------------------------
  # Empty state
  # ---------------------------------------------------------------------------

  describe "empty state" do
    test "renders the no-integrations card with the webhook-URL CTA when OAuth is disabled",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      assert html =~ "No Slack Integrations"
      assert html =~ "Add Slack via Webhook URL"
      refute html =~ "Add to Slack"
    end

    test "exposes the Add to Slack link when OAuth is configured", %{conn: conn} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      html = open_slack_tab(view)

      assert html =~ "Add to Slack"
      assert has_element?(view, "button[phx-click='slack_connect']", "Add to Slack")
    end
  end

  # ---------------------------------------------------------------------------
  # Webhook URL form
  # ---------------------------------------------------------------------------

  describe "webhook URL form" do
    test "opens the webhook URL form when the secondary CTA is clicked",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Add Slack via Webhook URL") |> render_click()
      html = render(view)

      assert html =~ "Slack Webhook URL"
      assert html =~ "Incoming Webhook"
      # Empty required fields reach the server, which answers in the form.
      assert has_element?(view, "#slack-form[novalidate]")
    end

    test "creates an integration on successful submit and shows it in the list",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Add Slack via Webhook URL") |> render_click()

      view
      |> form("#slack-form", %{
        "slack" => %{
          "name" => "Acme Channel",
          "webhook_url" => "https://hooks.slack.com/services/TABC/BABC/secrettoken",
          "webhook_channel_hint" => "#bookings",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      html = render(view)
      assert html =~ "Slack integration created"
      assert html =~ "Acme Channel"
      assert [%{name: "Acme Channel"}] = Slack.list_integrations(user.id)
    end

    test "keeps the form open and surfaces an error when the URL is malformed",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Add Slack via Webhook URL") |> render_click()

      view
      |> form("#slack-form", %{
        "slack" => %{
          "name" => "Bad URL",
          "webhook_url" => "https://example.com/not-slack",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      html = render(view)
      assert html =~ "hooks.slack.com"
      assert Slack.list_integrations(user.id) == []
    end

    test "closes the form and returns to the list", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Add Slack via Webhook URL") |> render_click()
      assert render(view) =~ "Slack Webhook URL"

      view |> element("button[aria-label='Close']") |> render_click()
      assert render(view) =~ "No Slack Integrations"
    end
  end

  # ---------------------------------------------------------------------------
  # Toggle integration
  # ---------------------------------------------------------------------------

  describe "toggle integration" do
    setup %{user: user} do
      integration =
        insert(:slack_integration,
          user: user,
          app_mode: :webhook_url,
          webhook_url_encrypted:
            Encryption.encrypt("https://hooks.slack.com/services/TABC/BABC/secrettoken"),
          bot_token_encrypted: nil,
          team_id: nil,
          channel_id: nil,
          channel_name: nil,
          is_active: true
        )

      {:ok, integration: integration}
    end

    test "pauses an active integration and confirms via flash and DB", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("#slack-toggle-#{integration.id}") |> render_click()

      assert render(view) =~ "Integration status updated"

      {:ok, refreshed} = Slack.get_integration(integration.id, user.id)
      refute refreshed.is_active
    end
  end

  # ---------------------------------------------------------------------------
  # Delete integration
  # ---------------------------------------------------------------------------

  describe "delete integration" do
    setup %{user: user} do
      integration =
        insert(:slack_integration,
          user: user,
          app_mode: :webhook_url,
          webhook_url_encrypted:
            Encryption.encrypt("https://hooks.slack.com/services/TABC/BABC/secrettoken"),
          bot_token_encrypted: nil,
          team_id: nil,
          channel_id: nil,
          channel_name: nil
        )

      {:ok, integration: integration}
    end

    test "deletes the integration after confirming in the modal", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button[aria-label^='Delete ']") |> render_click()
      assert render(view) =~ "Delete Slack integration"

      view |> element("#delete-slack-modal button", "Delete Integration") |> render_click()

      assert render(view) =~ "Slack integration deleted"
      assert render(view) =~ "No Slack Integrations"
      assert {:error, _reason} = Slack.get_integration(integration.id, user.id)
    end

    test "cancels deletion and leaves integration intact", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button[aria-label^='Delete ']") |> render_click()
      view |> element("#delete-slack-modal button", "Cancel") |> render_click()

      refute render(view) =~ "Slack integration deleted"
      assert {:ok, _integration} = Slack.get_integration(integration.id, user.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Delivery logs
  # ---------------------------------------------------------------------------

  describe "delivery logs" do
    setup %{user: user} do
      integration =
        insert(:slack_integration,
          user: user,
          app_mode: :webhook_url,
          webhook_url_encrypted:
            Encryption.encrypt("https://hooks.slack.com/services/TABC/BABC/secrettoken"),
          bot_token_encrypted: nil,
          team_id: nil,
          channel_id: nil,
          channel_name: nil
        )

      insert(:slack_delivery,
        integration: integration,
        event_type: "meeting.created",
        response_status: 200
      )

      {:ok, integration: integration}
    end

    test "opens the delivery-logs modal showing statistics", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Logs") |> render_click()
      html = render(view)

      assert html =~ "Total"
      assert html =~ "Success"
    end
  end

  # ---------------------------------------------------------------------------
  # Pending OAuth deep link
  # ---------------------------------------------------------------------------

  describe "?slack_pending deep link" do
    test "opens the channel-picker form for the matching integration", %{
      conn: conn,
      user: user
    } do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      pending =
        insert(:slack_integration,
          user: user,
          app_mode: :oauth,
          channel_id: nil,
          channel_name: nil
        )

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")
      html = render(view)

      assert html =~ "Finish Slack setup"
      assert html =~ "Pick a channel"
    end

    # The link reopens the form after a lost connection too, and the browser
    # then sends back everything it held, the ticked events included.
    test "a reconnecting page gets its ticked events back", %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      pending =
        insert(:slack_integration,
          user: user,
          app_mode: :oauth,
          channel_id: nil,
          channel_name: nil
        )

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")
      created = ~s(#slack-form input[type="checkbox"][value="meeting.created"])
      cancelled = ~s(#slack-form input[type="checkbox"][value="meeting.cancelled"])
      assert has_element?(view, created <> "[checked]")

      assert has_element?(view, ~s(#slack-form[phx-auto-recover="slack_recover"]))
      recover = &(view |> with_target("#automation-view") |> render_change("slack_recover", &1))

      recover.(%{"slack" => %{"events" => ["meeting.cancelled"]}})
      refute has_element?(view, created <> "[checked]")
      assert has_element?(view, cancelled <> "[checked]")

      # Unticked boxes send nothing at all.
      recover.(%{"slack" => %{"channel_id" => ""}})
      refute has_element?(view, cancelled <> "[checked]")
    end
  end

  # ---------------------------------------------------------------------------
  # Refresh channels button
  # ---------------------------------------------------------------------------

  describe "channel-picker refresh button" do
    setup %{user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      pending =
        insert(:slack_integration,
          user: user,
          app_mode: :oauth,
          channel_id: nil,
          channel_name: nil
        )

      {:ok, pending: pending}
    end

    test "re-invokes Slack.list_channels and refreshes the dropdown options", %{
      conn: conn,
      pending: pending
    } do
      # First load: a single channel
      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        body =
          Jason.encode!(%{
            "ok" => true,
            "channels" => [
              %{"id" => "C1", "name" => "bookings", "is_private" => false}
            ],
            "response_metadata" => %{"next_cursor" => ""}
          })

        {:ok, %{status: 200, body: body}}
      end)

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")

      initial_html = render_async(view)
      assert initial_html =~ "Finish Slack setup"
      assert initial_html =~ "#bookings"
      refute initial_html =~ "#new-channel"

      # Refresh load: a freshly-invited channel appears
      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        body =
          Jason.encode!(%{
            "ok" => true,
            "channels" => [
              %{"id" => "C1", "name" => "bookings", "is_private" => false},
              %{"id" => "C2", "name" => "new-channel", "is_private" => false}
            ],
            "response_metadata" => %{"next_cursor" => ""}
          })

        {:ok, %{status: 200, body: body}}
      end)

      view |> element("button", "Refresh") |> render_click()

      refreshed_html = render_async(view)
      assert refreshed_html =~ "#bookings"
      assert refreshed_html =~ "#new-channel"
    end

    test "shows the spinner in place of the arrow while the channels load", %{
      conn: conn,
      pending: pending
    } do
      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        send(test_pid, {:loading, self()})
        receive do: (:answer -> :ok)

        body =
          Jason.encode!(%{
            "ok" => true,
            "channels" => [%{"id" => "C1", "name" => "bookings", "is_private" => false}],
            "response_metadata" => %{"next_cursor" => ""}
          })

        {:ok, %{status: 200, body: body}}
      end)

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")
      assert_receive {:loading, load}, 5_000
      assert has_element?(view, "#slack-refresh-channels[disabled] .spinner")

      send(load, :answer)
      render_async(view)
      assert has_element?(view, "#slack-refresh-channels:not([disabled]) svg")
      refute has_element?(view, "#slack-refresh-channels .spinner")
    end
  end

  describe "channel loading in start_async" do
    test "runs with the LiveView's correlation id", %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      pending =
        insert(:slack_integration,
          user: user,
          app_mode: :oauth,
          channel_id: nil,
          channel_name: nil
        )

      test_pid = self()

      expect(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        send(test_pid, {:fetch_correlation_id, Logger.metadata()[:correlation_id]})
        {:error, %Mint.TransportError{reason: :timeout}}
      end)

      {:ok, view, _html} = live(conn, "/dashboard/automation?slack_pending=#{pending.id}")
      render_async(view)

      assert_received {:fetch_correlation_id, correlation_id}

      {:dictionary, dictionary} = Process.info(view.pid, :dictionary)
      live_view_metadata = Map.new(dictionary)[:"$logger_metadata$"] || %{}

      assert CorrelationId.valid?(correlation_id)
      assert correlation_id == live_view_metadata[:correlation_id]
    end
  end

  # ---------------------------------------------------------------------------
  # Feature access enforcement
  # ---------------------------------------------------------------------------

  describe "feature access enforcement" do
    test "blocks integration creation and surfaces a plan upgrade flash",
         %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        feature_access_checker:
          TymeslotWeb.Dashboard.Automation.SlackEventHandlersTest.InsufficientPlanChecker
      )

      {:ok, view, _html} = live(conn, "/dashboard/automation")
      open_slack_tab(view)

      view |> element("button", "Add Slack via Webhook URL") |> render_click()

      view
      |> form("#slack-form", %{
        "slack" => %{
          "name" => "Blocked",
          "webhook_url" => "https://hooks.slack.com/services/TABC/BABC/secrettoken",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      assert render(view) =~ "Automation is not included in your current plan."
      assert Slack.list_integrations(user.id) == []
    end
  end
end
