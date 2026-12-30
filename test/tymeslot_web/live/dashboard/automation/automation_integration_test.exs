# Test helper modules for feature access checking
defmodule TymeslotWeb.Dashboard.Automation.TestAccessChecker do
  @moduledoc false

  @spec check_access(any(), atom()) :: :ok | {:error, :insufficient_plan}
  def check_access(_user_id, :automations_allowed), do: {:error, :insufficient_plan}
  def check_access(_user_id, _feature), do: :ok
end

defmodule TymeslotWeb.Dashboard.Automation.TestAccessCheckerAllows do
  @moduledoc false

  @spec check_access(any(), atom()) :: :ok
  def check_access(_user_id, _feature), do: :ok
end

defmodule TymeslotWeb.Dashboard.Automation.TestAccessCheckerFails do
  @moduledoc false

  @spec check_access(any(), atom()) :: {:error, atom()}
  def check_access(_user_id, _feature), do: {:error, :checker_unavailable}
end

# Minimal HTTP client stubs for test connection UI tests.
# These avoid Mox cross-process coordination issues in LiveView tests.
defmodule TymeslotWeb.Dashboard.Automation.TestHTTPClientSuccess do
  @moduledoc false

  @spec post(String.t(), any(), any(), any()) :: {:ok, map()}
  def post(_url, _body, _headers, _opts), do: {:ok, %{status: 200, body: "OK"}}
end

defmodule TymeslotWeb.Dashboard.Automation.TestHTTPClientFailure do
  @moduledoc false

  @spec post(String.t(), any(), any(), any()) :: {:ok, map()}
  def post(_url, _body, _headers, _opts), do: {:ok, %{status: 503, body: "Service Unavailable"}}
end

defmodule TymeslotWeb.Dashboard.Automation.AutomationIntegrationTest do
  use TymeslotWeb.ConnCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integration
  @moduletag :automation

  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers
  import Tymeslot.TestFixtures
  import Tymeslot.Factory
  alias Tymeslot.ConfigTestHelpers
  alias Tymeslot.Notifications.ChannelFanout
  alias Tymeslot.Onboarding.OnboardingQueries
  alias Tymeslot.Repo
  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookSchema
  alias Tymeslot.Workers.WebhookWorker

  setup %{conn: conn} do
    # Create a user and log them in
    user = create_user_fixture()
    {:ok, user} = OnboardingQueries.mark_onboarding_complete(user)

    ConfigTestHelpers.with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker
    )

    ConfigTestHelpers.with_scoped_config(:tymeslot,
      dashboard_additional_hooks: [],
      feature_placeholder_components: %{}
    )

    conn = log_in_user(conn, user)
    {:ok, conn: conn, user: user}
  end

  describe "Webhooks flow (core mode - no feature gating)" do
    test "can create, edit, and delete a webhook", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")

      # 1. Initial empty state
      assert render(view) =~ "No Webhooks Yet"

      # 2. Open create form
      view
      |> element("button", "Create Your First Webhook")
      |> render_click()

      assert render(view) =~ "Create Webhook"

      # 3. Fill and submit create form
      view
      |> form("#webhook-form", %{
        "webhook" => %{
          "name" => "My n8n Webhook",
          "url" => "https://example.com/webhook",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      assert render(view) =~ "Webhook created successfully"
      assert render(view) =~ "My n8n Webhook"
      assert render(view) =~ "meeting.created"

      # Verify DB
      [webhook] = Webhooks.list_webhooks(user.id)
      assert webhook.name == "My n8n Webhook"
      assert webhook.url == "https://example.com/webhook"
      assert webhook.is_active

      # The new webhook opens with its signing token, ready to copy
      assert has_element?(view, "#webhook_token_display[value='#{webhook.webhook_token}']")
      assert has_element?(view, "#copy-webhook-token[data-copy-text='#{webhook.webhook_token}']")
      refute has_element?(view, "#automation-view[data-action='tabs']")

      # Not the button that was just pressed, which would take the focus with it
      refute has_element?(view, "#webhook-create-submit")
      assert has_element?(view, "#webhook-edit-submit", "Update Webhook")

      view |> element("#webhook-form button", "Cancel") |> render_click()

      # The page returns to the top when this changes
      assert has_element?(view, "#automation-view[phx-hook='ScrollReset'][data-action='tabs']")

      # 4. Toggle status
      view
      |> element("button[role='switch']")
      |> render_click()

      assert render(view) =~ "Webhook status updated"
      assert render(view) =~ "Disabled"

      [webhook] = Webhooks.list_webhooks(user.id)
      refute webhook.is_active

      # 5. Open edit form
      view
      |> element("button[aria-label='Edit Webhook']")
      |> render_click()

      assert render(view) =~ "Edit Webhook"

      # 6. Update webhook
      view
      |> form("#webhook-form", %{
        "webhook" => %{
          "name" => "Updated Webhook Name",
          "url" => "https://example.com/updated",
          "events" => ["meeting.created", "meeting.cancelled"]
        }
      })
      |> render_submit()

      assert render(view) =~ "Webhook updated successfully"
      assert render(view) =~ "Updated Webhook Name"
      refute has_element?(view, "#webhook-form")

      [webhook] = Webhooks.list_webhooks(user.id)
      assert webhook.name == "Updated Webhook Name"
      assert webhook.url == "https://example.com/updated"
      assert "meeting.cancelled" in webhook.events

      # 7. Delete webhook
      view
      |> element("button[aria-label='Delete #{webhook.name}']")
      |> render_click()

      assert render(view) =~ "Delete webhook"

      view
      |> element("#delete-webhook-modal button", "Delete Webhook")
      |> render_click()

      assert render(view) =~ "Webhook deleted successfully"
      assert render(view) =~ "No Webhooks Yet"

      assert Webhooks.list_webhooks(user.id) == []
    end

    test "validation errors are shown", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view
      |> element("button", "Create Your First Webhook")
      |> render_click()

      # Submit empty form
      view
      |> form("#webhook-form", %{
        "webhook" => %{
          "name" => "",
          "url" => "not-a-url"
        }
      })
      |> render_submit()

      # The errors are returned from WebhookInputProcessor via AutomationSettingsComponent
      assert render(view) =~ "Name cannot be empty"

      assert render(view) =~
               "Enter a full address starting with https://, for example https://example.com"
    end
  end

  describe "Filling in the webhook form" do
    setup %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")
      view |> element("button", "Create Your First Webhook") |> render_click()

      {:ok, view: view}
    end

    # Leaving a field is what tells the server its value.
    defp leave_field(view, field, value) do
      view
      |> element("#webhook-form input[name='webhook[#{field}]']")
      |> render_blur(%{"value" => value})
    end

    defp event_box(event), do: "#webhook-form input[type='checkbox'][value='#{event}']"

    defp click_event(view, event), do: view |> element(event_box(event)) |> render_click()

    test "the ticked events unlock the submit button and are the ones stored", %{
      view: view,
      user: user
    } do
      locked = "#webhook-create-submit[disabled]"

      leave_field(view, "name", "My n8n Webhook")
      leave_field(view, "url", "https://example.com/webhook")

      assert has_element?(view, locked)

      assert has_element?(
               view,
               "#webhook-submit-hint",
               "At least one event subscription is required."
             )

      click_event(view, "meeting.rescheduled")
      assert has_element?(view, event_box("meeting.rescheduled") <> "[checked]")
      refute has_element?(view, locked)

      click_event(view, "meeting.rescheduled")
      refute has_element?(view, event_box("meeting.rescheduled") <> "[checked]")
      assert has_element?(view, locked)

      # A single meeting's event brings the same event for a series with it.
      click_event(view, "meeting.cancelled")
      assert has_element?(view, event_box("meeting.series_cancelled") <> "[checked]")

      # Nothing passed here: the form carries what the page itself holds.
      view |> form("#webhook-form") |> render_submit()

      assert [webhook] = Webhooks.list_webhooks(user.id)
      assert webhook.name == "My n8n Webhook"
      assert webhook.url == "https://example.com/webhook"
      assert Enum.sort(webhook.events) == ["meeting.cancelled", "meeting.series_cancelled"]
    end

    test "leaving a bad address names the problem and keeps the button locked until it is fixed",
         %{view: view} do
      error = "Enter a full address starting with https://"

      leave_field(view, "name", "My n8n Webhook")
      click_event(view, "meeting.created")
      leave_field(view, "url", "not-a-url")

      assert has_element?(view, "#webhook-form", error)
      assert has_element?(view, "#webhook-create-submit[disabled]")

      leave_field(view, "url", "https://example.com/webhook")

      refute has_element?(view, "#webhook-form", error)
      refute has_element?(view, "#webhook-create-submit[disabled]")
    end
  end

  describe "Cancelling a delete" do
    test "keeps the webhook when the delete confirmation is cancelled", %{
      conn: conn,
      user: user
    } do
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Keep Me Webhook",
            url: "https://example.com/keep",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view
      |> element("button[aria-label='Delete #{webhook.name}']")
      |> render_click()

      assert has_element?(view, "#delete-webhook-modal[style*='display: flex']")

      view |> element("#delete-webhook-modal button", "Cancel") |> render_click()

      refute has_element?(view, "#delete-webhook-modal[style*='display: flex']")
      assert [%{id: id}] = Webhooks.list_webhooks(user.id)
      assert id == webhook.id
      assert render(view) =~ "Keep Me Webhook"
      refute render(view) =~ "Webhook deleted successfully"
    end
  end

  describe "Webhook form close button" do
    test "the labelled close icon closes the form without creating a webhook",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view
      |> element("button", "Create Your First Webhook")
      |> render_click()

      assert has_element?(view, "#webhook-form")

      # Nothing filled in yet: the reason the submit is disabled is on the page.
      assert has_element?(view, "#webhook-submit-hint", "Webhook name is required.")

      assert has_element?(
               view,
               "button[type='submit'][disabled][aria-describedby='webhook-submit-hint']"
             )

      close = ~s(button[aria-label="Close"][phx-click="close_webhook_form"])
      assert has_element?(view, close)

      view |> element(close) |> render_click()

      refute has_element?(view, "#webhook-form")
      assert render(view) =~ "No Webhooks Yet"
      assert Webhooks.list_webhooks(user.id) == []
    end
  end

  describe "Token regeneration flow" do
    setup %{user: user} do
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      {:ok, webhook: webhook}
    end

    test "user can regenerate the security token from the edit form", %{
      conn: conn,
      user: user,
      webhook: webhook
    } do
      original_token = webhook.webhook_token

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      # Open edit form — token is displayed there with the Regenerate button
      view
      |> element("button[aria-label='Edit Webhook']")
      |> render_click()

      assert render(view) =~ "Edit Webhook"

      # Click "Regenerate" button in the edit form to open the confirmation modal
      view
      |> element("button[phx-click='show_regenerate_token_modal']")
      |> render_click()

      assert render(view) =~ "Regenerate token"

      # Confirm the regeneration via the danger button in the modal
      view
      |> element("#regenerate-token-modal .action-button--danger")
      |> render_click()

      assert render(view) =~ "Security token regenerated"

      # A new, different token was persisted
      [updated_webhook] = Webhooks.list_webhooks(user.id)
      assert updated_webhook.webhook_token != original_token
      assert String.starts_with?(updated_webhook.webhook_token, "ts_")
    end
  end

  describe "Cancelling token regeneration" do
    test "keeps the existing token when the confirmation is cancelled", %{
      conn: conn,
      user: user
    } do
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view |> element("button[aria-label='Edit Webhook']") |> render_click()

      view
      |> element("button[phx-click='show_regenerate_token_modal']")
      |> render_click()

      assert has_element?(view, "#regenerate-token-modal[style*='display: flex']")

      view |> element("#regenerate-token-modal button", "Cancel") |> render_click()

      refute has_element?(view, "#regenerate-token-modal[style*='display: flex']")
      assert [%{webhook_token: token}] = Webhooks.list_webhooks(user.id)
      assert token == webhook.webhook_token
      refute render(view) =~ "Security token regenerated"
    end
  end

  describe "Test connection flow" do
    setup %{user: user} do
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      {:ok, webhook: webhook}
    end

    test "shows success when the endpoint responds with 2xx", %{conn: conn} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        http_client_module: TymeslotWeb.Dashboard.Automation.TestHTTPClientSuccess
      )

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view
      |> element("button[id^='webhook-test-']")
      |> render_click()

      assert render(view) =~ "Webhook test successful"
    end

    test "shows an error when the endpoint returns a non-2xx status", %{conn: conn} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        http_client_module: TymeslotWeb.Dashboard.Automation.TestHTTPClientFailure
      )

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view
      |> element("button[id^='webhook-test-']")
      |> render_click()

      assert render(view) =~ "Test failed"
    end
  end

  describe "Editing a webhook whose stored name predates the length limit" do
    test "saves a change to its events alone", %{conn: conn, user: user} do
      stored = String.duplicate("w", 150)

      webhook =
        insert(:webhook,
          user: user,
          name: stored,
          url: "https://example.com/webhook",
          events: ["meeting.created"]
        )

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view |> element("button[aria-label='Edit Webhook']") |> render_click()

      view
      |> form("#webhook-form", %{
        "webhook" => %{
          "name" => stored,
          "url" => "https://example.com/webhook",
          "events" => ["meeting.created", "meeting.cancelled"]
        }
      })
      |> render_submit()

      assert render(view) =~ "Webhook updated successfully"

      saved = Repo.get!(WebhookSchema, webhook.id)
      assert saved.name == stored
      assert "meeting.cancelled" in saved.events
    end
  end

  describe "Delivery logs modal" do
    setup %{user: user} do
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      {:ok, webhook: webhook}
    end

    test "opens and shows delivery statistics for a webhook", %{conn: conn, webhook: webhook} do
      insert(:webhook_delivery, webhook: webhook, event_type: "meeting.created")

      {:ok, view, _html} = live(conn, "/dashboard/automation")

      view
      |> element("button[id^='webhook-logs-']")
      |> render_click()

      html = render(view)
      assert html =~ "Total"
      assert html =~ "Success"
      assert html =~ "Failed"
    end

    test "answers a webhook deleted from another tab with a message, not a crash", %{
      conn: conn,
      user: user,
      webhook: webhook
    } do
      {:ok, view, _html} = live(conn, "/dashboard/automation")

      # Another tab deletes it after this one rendered the list.
      {:ok, _deleted} = Webhooks.delete_webhook(user.id, webhook.id)

      view
      |> element("button[id^='webhook-logs-']")
      |> render_click()

      assert render(view) =~ "Webhook not found"
      assert Process.alive?(view.pid)
    end
  end

  describe "Server-side feature gating" do
    setup %{user: user} do
      # Create a test meeting for webhook triggering
      meeting = insert(:meeting, organizer_user: user)

      {:ok, meeting: meeting}
    end

    test "triggers webhooks when no feature_access_checker is configured", %{
      user: user,
      meeting: meeting
    } do
      # Create a webhook
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      # Clear any configured feature access checker safely
      ConfigTestHelpers.with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        Tymeslot.Features.DefaultAccessChecker
      )

      assert :ok = ChannelFanout.dispatch(:meeting_created, meeting)

      assert_enqueued(worker: WebhookWorker, args: delivery_args(webhook, meeting))
    end

    test "blocks webhooks when feature_access_checker denies access", %{
      user: user,
      meeting: meeting
    } do
      # Create a webhook
      {:ok, _webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      # Configure a test feature access checker that denies access safely
      ConfigTestHelpers.with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        TymeslotWeb.Dashboard.Automation.TestAccessChecker
      )

      assert {:error, :insufficient_plan} = ChannelFanout.dispatch(:meeting_created, meeting)

      assert all_enqueued(worker: WebhookWorker) == []
    end

    test "allows webhooks when feature_access_checker grants access", %{
      user: user,
      meeting: meeting
    } do
      # Create a webhook
      {:ok, webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      # Configure a test feature access checker that grants access safely
      ConfigTestHelpers.with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        TymeslotWeb.Dashboard.Automation.TestAccessCheckerAllows
      )

      assert :ok = ChannelFanout.dispatch(:meeting_created, meeting)

      assert_enqueued(worker: WebhookWorker, args: delivery_args(webhook, meeting))
    end

    test "handles feature_access_checker errors gracefully", %{
      user: user,
      meeting: meeting
    } do
      # Create a webhook
      {:ok, _webhook} =
        Webhooks.create_webhook(
          user.id,
          %{
            name: "Test Webhook",
            url: "https://example.com/webhook",
            events: ["meeting.created"]
          },
          recent_auth(user.id)
        )

      # Configure a test feature access checker that returns an error safely
      ConfigTestHelpers.with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        TymeslotWeb.Dashboard.Automation.TestAccessCheckerFails
      )

      assert {:error, :feature_access_checker_failed} =
               ChannelFanout.dispatch(:meeting_created, meeting)

      assert all_enqueued(worker: WebhookWorker) == []
    end
  end

  defp delivery_args(webhook, meeting) do
    %{
      "webhook_id" => webhook.id,
      "event_type" => "meeting.created",
      "meeting_id" => meeting.id
    }
  end
end
