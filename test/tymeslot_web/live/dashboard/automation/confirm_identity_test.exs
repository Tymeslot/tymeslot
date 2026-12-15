defmodule TymeslotWeb.Dashboard.Automation.ConfirmIdentityTest do
  @moduledoc """
  Journeys through the recent sign-in guard on the automation page: a host
  whose sign-in is no longer recent is refused a change that would send
  booking details somewhere new, is asked to confirm who they are, and the
  change is then made for them without retyping it.

  Each refusal is driven by aging the session after the form opened, so the
  context's own check is what refuses, not the step that opens the form.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :automation
  @moduletag :security
  @moduletag :live

  import Mox
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory
  import Tymeslot.TestFixtures

  alias Tymeslot.ConfigTestHelpers
  alias Tymeslot.Onboarding.OnboardingQueries
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Slack
  alias Tymeslot.Telegram
  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookSchema

  setup :verify_on_exit!

  @password "Password123!"
  @dialog "#confirm-identity-modal"

  setup %{conn: conn} do
    user = create_user_fixture()
    {:ok, user} = OnboardingQueries.mark_onboarding_complete(user)

    ConfigTestHelpers.with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      dashboard_additional_hooks: [],
      feature_placeholder_components: %{}
    )

    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    {:ok, conn: conn, user: user}
  end

  defp confirm(view) do
    view
    |> form("#confirm-identity-form", confirm_identity: %{password: @password})
    |> render_submit()
  end

  defp cancel(view),
    do: view |> element("#confirm-identity-modal button", "Cancel") |> render_click()

  describe "a new webhook" do
    defp submit_webhook(view) do
      view
      |> form("#webhook-form", %{
        "webhook" => %{
          "name" => "Bookings",
          "url" => "https://hooks.example.com/bookings",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()
    end

    test "is refused while the sign-in has lapsed, and created once confirmed",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      view |> element("button", "Create Your First Webhook") |> render_click()
      refute has_element?(view, @dialog)

      age_sessions(user)
      submit_webhook(view)

      assert has_element?(view, @dialog, "Confirm it's you")
      assert Webhooks.list_webhooks(user.id) == []

      confirm(view)

      refute has_element?(view, @dialog)

      assert [%{name: "Bookings", url: "https://hooks.example.com/bookings"}] =
               Webhooks.list_webhooks(user.id)

      assert render(view) =~ "Webhook created successfully"
    end

    test "is left unsaved when the confirmation is cancelled", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      view |> element("button", "Create Your First Webhook") |> render_click()

      age_sessions(user)
      submit_webhook(view)
      cancel(view)

      refute has_element?(view, @dialog)
      assert has_element?(view, "#webhook-form")
      assert Webhooks.list_webhooks(user.id) == []
    end

    test "asks before the form opens when the sign-in has already lapsed",
         %{conn: conn, user: user} do
      age_sessions(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")

      view |> element("button", "Create Your First Webhook") |> render_click()

      assert has_element?(view, @dialog)
      refute has_element?(view, "#webhook-form")
    end
  end

  describe "editing a webhook" do
    setup %{user: user} do
      %{
        webhook:
          insert(:webhook,
            user: user,
            name: "Bookings",
            url: "https://hooks.example.com/bookings",
            events: ["meeting.created"]
          )
      }
    end

    defp open_edit(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      view |> element("button[aria-label='Edit Webhook']") |> render_click()
      view
    end

    defp submit_edit(view, url) do
      view
      |> form("#webhook-form", %{
        "webhook" => %{"name" => "Renamed", "url" => url, "events" => ["meeting.created"]}
      })
      |> render_submit()
    end

    test "to a new URL is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user, webhook: webhook} do
      view = open_edit(conn)

      age_sessions(user)
      submit_edit(view, "https://hooks.example.com/moved")

      assert has_element?(view, @dialog)
      assert Repo.get!(WebhookSchema, webhook.id).url == "https://hooks.example.com/bookings"

      confirm(view)

      refute has_element?(view, @dialog)

      assert %{name: "Renamed", url: "https://hooks.example.com/moved"} =
               Repo.get!(WebhookSchema, webhook.id)
    end

    test "without changing the URL needs no confirmation",
         %{conn: conn, user: user, webhook: webhook} do
      view = open_edit(conn)

      age_sessions(user)
      submit_edit(view, webhook.url)

      refute has_element?(view, @dialog)
      assert Repo.get!(WebhookSchema, webhook.id).name == "Renamed"
    end
  end

  describe "a Slack integration" do
    @slack_url "https://hooks.slack.com/services/TABC123/BABC123/sometoken123"

    setup do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_notifications_allowed: true,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      :ok
    end

    defp open_slack_tab(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      view |> element("button", "Slack") |> render_click()
      view
    end

    test "installed through Slack asks first while the sign-in has lapsed, then goes to Slack",
         %{conn: conn, user: user} do
      view = open_slack_tab(conn)

      age_sessions(user)
      view |> element("button[phx-click='slack_connect']") |> render_click()

      assert has_element?(view, @dialog, "Confirm it's you")

      confirm(view)

      assert {"https://slack.com/oauth/v2/authorize?" <> _query, _flash} = assert_redirect(view)
    end

    test "added by webhook URL is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user} do
      view = open_slack_tab(conn)
      view |> element("button", "Add via webhook URL") |> render_click()

      age_sessions(user)

      view
      |> form("form[phx-submit='slack_save_webhook']", %{
        "slack" => %{
          "name" => "Team Bookings",
          "webhook_url" => @slack_url,
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      assert has_element?(view, @dialog)
      assert Slack.list_integrations(user.id) == []

      confirm(view)

      refute has_element?(view, @dialog)
      assert [%{name: "Team Bookings", app_mode: :webhook_url}] = Slack.list_integrations(user.id)
    end

    test "asks before the webhook URL form opens when the sign-in has already lapsed",
         %{conn: conn, user: user} do
      age_sessions(user)
      view = open_slack_tab(conn)

      view |> element("button", "Add via webhook URL") |> render_click()

      assert has_element?(view, @dialog)
      refute has_element?(view, "form[phx-submit='slack_save_webhook']")
    end

    test "reconnected through Slack asks first while the sign-in has lapsed, then goes to Slack",
         %{conn: conn, user: user} do
      insert(:slack_integration,
        user: user,
        app_mode: :oauth,
        bot_token_encrypted: Encryption.encrypt("xoxb-test-token"),
        channel_id: nil,
        channel_name: nil
      )

      view = open_slack_tab(conn)

      age_sessions(user)
      view |> element("button", "Reconnect") |> render_click()

      assert has_element?(view, @dialog)

      confirm(view)

      assert {"https://slack.com/oauth/v2/authorize?" <> _query, _flash} = assert_redirect(view)
    end
  end

  describe "a Slack channel" do
    setup %{user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        slack_notifications_allowed: true,
        slack_oauth_available: true,
        slack_client_id: "test-client-id"
      )

      stub(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        channels = [
          %{"id" => "C123", "name" => "bookings", "is_private" => false},
          %{"id" => "C999", "name" => "everyone", "is_private" => false}
        ]

        body = Jason.encode!(%{"ok" => true, "channels" => channels})
        {:ok, %{status: 200, body: body}}
      end)

      integration =
        insert(:slack_integration,
          user: user,
          app_mode: :oauth,
          bot_token_encrypted: Encryption.encrypt("xoxb-test-token"),
          channel_id: "C123",
          channel_name: "#bookings",
          is_active: true
        )

      {:ok, integration: integration}
    end

    # The hidden channel name follows the picked id only after a validation
    # round, so each pick is a change and then a submit.
    defp pick_channel(view, submit, values) do
      view |> form("#slack-form") |> render_change(%{"slack" => values})
      view |> form("form[phx-submit='#{submit}']") |> render_submit(%{"slack" => values})
    end

    defp open_edit(conn, integration) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      view |> element("button", "Slack") |> render_click()

      view
      |> element(~s([phx-click*='slack_show_edit_form'][phx-click*='"id":#{integration.id}']))
      |> render_click()

      render_async(view)
      view
    end

    test "changed in the edit form is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user, integration: integration} do
      view = open_edit(conn, integration)

      age_sessions(user)
      pick_channel(view, "slack_update", %{"channel_id" => "C999"})

      assert has_element?(view, @dialog)
      assert Repo.reload!(integration).channel_id == "C123"

      confirm(view)

      refute has_element?(view, @dialog)
      assert %{channel_id: "C999", channel_name: "everyone"} = Repo.reload!(integration)
    end

    test "kept in the edit form needs no confirmation",
         %{conn: conn, user: user, integration: integration} do
      view = open_edit(conn, integration)

      age_sessions(user)
      pick_channel(view, "slack_update", %{"channel_id" => "C123", "name" => "Renamed"})

      refute has_element?(view, @dialog)
      assert %{channel_id: "C123", name: "Renamed"} = Repo.reload!(integration)
    end

    test "picked after a disconnect is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user, integration: integration} do
      {:ok, pending} = Slack.disconnect(integration)
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation?slack_pending=#{pending.id}")
      render_async(view)

      age_sessions(user)
      pick_channel(view, "slack_save_channel", %{"channel_id" => "C999"})

      assert has_element?(view, @dialog)
      assert Repo.reload!(pending).channel_id == nil

      confirm(view)

      refute has_element?(view, @dialog)
      assert Repo.reload!(pending).channel_id == "C999"
    end
  end

  describe "a Telegram integration" do
    setup do
      ConfigTestHelpers.with_scoped_config(:tymeslot, telegram_notifications_allowed: true)
      :ok
    end

    defp open_telegram_tab(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      view |> element("button", "Telegram") |> render_click()
      view
    end

    test "with its own bot is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot, telegram_shared_bot: false)
      test_pid = self()

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        send(test_pid, :telegram_test_sent)
        {:ok, %{status: 200, body: ~s({"ok":true,"result":{}})}}
      end)

      view = open_telegram_tab(conn)
      view |> element("[phx-click*='show_telegram_form']") |> render_click()

      age_sessions(user)

      view
      |> form("#telegram-form", %{
        "telegram" => %{
          "name" => "Booking Alerts",
          "bot_token" => "1234567890:ABCdefGHIjklMNOpqrSTUvwxyz123456789",
          "chat_id" => "100001",
          "events" => ["meeting.created"]
        }
      })
      |> render_submit()

      assert has_element?(view, @dialog)
      assert Telegram.list_integrations(user.id) == []
      refute_received :telegram_test_sent, "a refused save must send no test message"

      confirm(view)

      refute has_element?(view, @dialog)
      assert [%{name: "Booking Alerts", chat_id: "100001"}] = Telegram.list_integrations(user.id)
      assert_received :telegram_test_sent
      refute_received :telegram_test_sent, "the resumed save must send one test message"
    end

    test "linked through the shared bot asks first while the sign-in has lapsed, then starts linking",
         %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        telegram_shared_bot: true,
        telegram_bot_username: "TestBot"
      )

      view = open_telegram_tab(conn)

      age_sessions(user)
      view |> element("button", "Add Telegram Account") |> render_click()

      assert has_element?(view, @dialog)
      refute has_element?(view, "#telegram-form")
      assert Telegram.list_integrations(user.id) == []

      confirm(view)

      refute has_element?(view, @dialog)
      assert [%{chat_id: nil, link_token_hash: "" <> _hash}] = Telegram.list_integrations(user.id)
      assert render(view) =~ "https://t.me/TestBot?start="
    end

    test "with its own bot moved to a new chat is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot, telegram_shared_bot: false)
      integration = insert(:telegram_integration, user: user, chat_id: "100001")

      view = open_telegram_tab(conn)

      view
      |> element(~s([phx-click*='show_edit_telegram_form'][phx-click*='"id":#{integration.id}']))
      |> render_click()

      age_sessions(user)

      view
      |> form("#telegram-form", %{
        "telegram" => %{"name" => integration.name, "chat_id" => "200002"}
      })
      |> render_submit()

      assert has_element?(view, @dialog)
      assert Repo.reload!(integration).chat_id == "100001"

      confirm(view)

      refute has_element?(view, @dialog)
      assert Repo.reload!(integration).chat_id == "200002"
    end

    test "linked through the shared bot and reconnected asks first while the sign-in has lapsed, then issues a link",
         %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        telegram_shared_bot: true,
        telegram_bot_username: "TestBot"
      )

      integration =
        insert(:telegram_integration,
          user: user,
          bot_mode: :shared,
          bot_token_encrypted: nil,
          chat_id: nil
        )

      view = open_telegram_tab(conn)

      age_sessions(user)
      view |> element("button", "Connect") |> render_click()

      assert has_element?(view, @dialog)
      assert Repo.reload!(integration).link_token_hash == nil

      confirm(view)

      refute has_element?(view, @dialog)
      assert "" <> _hash = Repo.reload!(integration).link_token_hash
      assert render(view) =~ "https://t.me/TestBot?start="
    end

    test "linked through the shared bot asks again for an expired link while the sign-in has lapsed",
         %{conn: conn, user: user} do
      ConfigTestHelpers.with_scoped_config(:tymeslot,
        telegram_shared_bot: true,
        telegram_bot_username: "TestBot"
      )

      view = open_telegram_tab(conn)
      view |> element("button", "Add Telegram Account") |> render_click()
      assert [%{link_token_hash: first_hash} = stub] = Telegram.list_integrations(user.id)

      # The expiry reaches the form through the LiveView, a hop later.
      send(view.pid, {:telegram_link_expired, stub.id})
      eventually(fn -> assert render(view) =~ "Link Expired" end)

      age_sessions(user)
      view |> element("button", "Generate New Link") |> render_click()

      assert has_element?(view, @dialog)
      assert Repo.reload!(stub).link_token_hash == first_hash

      confirm(view)

      refute has_element?(view, @dialog)
      refute Repo.reload!(stub).link_token_hash == first_hash
      refute render(view) =~ "Link Expired"
    end
  end
end
