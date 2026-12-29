defmodule TymeslotWeb.Dashboard.ViewFocusTest do
  @moduledoc """
  A dashboard page that swaps its list for an editor hands the keyboard focus
  to the editor's heading, and on closing gives it back to the button the
  editor is opened from. An editor opened by its address takes no focus.

  Each target is also looked up on the page, since the browser ignores one that
  is not there. `TymeslotWeb.E2E.EditorFocusTest` follows the focus itself.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :dashboard
  @moduletag :live

  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory
  import TymeslotWeb.PollDashboardHelpers

  alias Tymeslot.ConfigTestHelpers
  alias Tymeslot.Polls
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks

  @page_title "dashboard-page-title"

  setup %{conn: conn} do
    TestMocks.setup_calendar_mocks(events: [])

    ConfigTestHelpers.with_scoped_config(:tymeslot,
      telegram_notifications_allowed: true,
      telegram_shared_bot: false,
      slack_notifications_allowed: true,
      slack_oauth_available: true,
      slack_client_id: "test-client-id",
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      dashboard_additional_hooks: [],
      feature_placeholder_components: %{}
    )

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user, timezone: "Etc/UTC")
    insert(:calendar_integration, user: user, is_active: true)

    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    {:ok, conn: conn, user: user}
  end

  defp press(view, selector, text \\ nil), do: view |> element(selector, text) |> render_click()

  # The view that opened: its heading is on the page, focusable from a script,
  # and is what takes the focus.
  defp assert_opened(view, heading) do
    assert_push_event(view, "focus", %{id: ^heading})
    assert has_element?(view, "##{heading}[tabindex='-1']")
  end

  # The view that closed: the focus goes to the button pressed to open it.
  defp assert_closed(view, opener) do
    assert_push_event(view, "focus", %{id: ^opener, fallbacks: fallbacks})
    assert has_element?(view, "button##{opener}:not([disabled])")
    assert List.last(fallbacks) == @page_title
    assert has_element?(view, "h1##{@page_title}[tabindex='-1']")
  end

  describe "polls" do
    setup %{user: user} do
      deadline = DateTime.add(DateTime.utc_now(:second), 3, :day)

      poll =
        insert(:poll,
          user: user,
          status: :open,
          title: "Offsite",
          timezone: "Etc/UTC",
          meeting_type_id: nil,
          deadline_at: deadline
        )

      insert(:poll_time_slot, poll: poll, start_time: DateTime.add(deadline, 4, :day))
      {:ok, poll: poll}
    end

    defp open_polls(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      refute_push_event(view, "focus", %{}, 0)
      view
    end

    defp open_results(conn, poll) do
      view = open_polls(conn)
      press(view, "#poll-open-#{poll.id}")
      await_slot_health(view)
      assert_opened(view, "poll-results-title")
      view
    end

    test "the new-poll form", %{conn: conn} do
      view = open_polls(conn)

      press(view, "#new-poll-button")
      assert_opened(view, "poll-form-title")

      press(view, "button[phx-click='cancel_poll_form']")
      assert_closed(view, "new-poll-button")
    end

    test "a poll's results", %{conn: conn, poll: poll} do
      view = open_results(conn, poll)

      press(view, "button[phx-click='deselect_poll']")
      assert_closed(view, "poll-open-#{poll.id}")
    end

    test "the editor of an open poll, cancelled and saved", %{conn: conn, poll: poll} do
      view = open_results(conn, poll)

      press(view, "#poll-edit-button")
      assert_opened(view, "poll-editor-title")
      press(view, "button[phx-click='cancel_edit_poll_details']")
      assert_closed(view, "poll-edit-button")

      press(view, "#poll-edit-button")
      assert_opened(view, "poll-editor-title")

      view
      |> form("[data-testid='poll-details-form']", %{"poll" => %{"title" => "Team offsite"}})
      |> render_submit()

      assert_closed(view, "poll-edit-button")
    end

    test "a draft, whose card opens the form", %{conn: conn, user: user} do
      draft = insert(:poll, user: user, status: :draft, title: "Draft", timezone: "Etc/UTC")
      view = open_polls(conn)

      press(view, "#poll-open-#{draft.id}")
      assert_opened(view, "poll-form-title")

      press(view, "button[phx-click='cancel_poll_form']")
      assert_closed(view, "poll-open-#{draft.id}")
    end

    test "a deleted poll leaves the page's title", %{conn: conn, poll: poll, user: user} do
      {:ok, _poll} = Polls.cancel_poll(poll.id, user.id)
      view = open_polls(conn)
      press(view, "#poll-open-#{poll.id}")
      assert_opened(view, "poll-results-title")

      press(view, "button[phx-click='request_delete_poll']")
      press(view, ~s|button[phx-click*='"delete_poll"']|)

      assert_push_event(view, "focus", %{id: @page_title, fallbacks: []})
      refute has_element?(view, "#poll-open-#{poll.id}")
    end
  end

  describe "meeting types" do
    setup %{conn: conn, user: user} do
      type = insert(:meeting_type, user: user, name: "Discovery Call")
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
      refute_push_event(view, "focus", %{}, 0)
      {:ok, view: view, type: type}
    end

    test "the add form", %{view: view} do
      press(view, "#add-meeting-type-button")
      assert_opened(view, "meeting-type-editor-title")

      press(view, "button[phx-click='toggle_add_form']", "Cancel")
      assert_closed(view, "add-meeting-type-button")
    end

    test "the edit form", %{view: view, type: type} do
      press(view, "#meeting-type-card-edit-#{type.id}")
      assert_opened(view, "meeting-type-editor-title")

      press(view, "button[phx-click='close_edit_overlay']", "Done")
      assert_closed(view, "meeting-type-card-edit-#{type.id}")
    end
  end

  describe "the theme customiser" do
    test "opened by its button and closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/pages")
      refute_push_event(view, "focus", %{}, 0)

      press(view, "#customise-theme-1")
      assert_patch(view, ~p"/dashboard/pages/customize/1")
      assert_opened(view, "theme-customisation-title")

      press(view, "button[phx-click='close_customization']")
      assert_patch(view, ~p"/dashboard/pages")
      assert_closed(view, "customise-theme-1")
    end

    test "opened by its address", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/pages/customize/1")

      assert has_element?(view, "#theme-customisation-title")
      refute_push_event(view, "focus", %{})
    end
  end

  describe "automation" do
    defp open_automation(conn, tab) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
      if tab, do: press(view, "[role='tab']", tab)
      refute_push_event(view, "focus", %{}, 0)
      view
    end

    test "the webhook form", %{conn: conn, user: user} do
      webhook = insert(:webhook, user: user)
      view = open_automation(conn, nil)

      press(view, "#webhook-add")
      assert_opened(view, "webhook-form-title")
      press(view, "button[phx-click='close_webhook_form']", "Cancel")
      assert_closed(view, "webhook-add")

      press(view, "#webhook-edit-#{webhook.id}")
      assert_opened(view, "webhook-form-title")
      press(view, "button[phx-click='close_webhook_form']", "Cancel")
      assert_closed(view, "webhook-edit-#{webhook.id}")
    end

    test "the Telegram form", %{conn: conn, user: user} do
      integration = insert(:telegram_integration, user: user)
      view = open_automation(conn, "Telegram")

      press(view, "#telegram-add")
      assert_opened(view, "telegram-form-title")
      press(view, "button[phx-click='close_telegram_form']", "Cancel")
      assert_closed(view, "telegram-add")

      press(view, "#telegram-edit-#{integration.id}")
      assert_opened(view, "telegram-form-title")

      view
      |> form("#telegram-form", %{"telegram" => %{"name" => "Renamed"}})
      |> render_submit()

      assert_closed(view, "telegram-edit-#{integration.id}")
    end

    test "the Slack form", %{conn: conn, user: user} do
      # By webhook URL, whose form asks Slack for no channels.
      integration =
        insert(:slack_integration,
          user: user,
          app_mode: :webhook_url,
          team_id: nil,
          channel_id: nil,
          channel_name: nil,
          bot_token_encrypted: nil,
          webhook_url_encrypted:
            Encryption.encrypt("https://hooks.slack.com/services/TABC/BABC/secrettoken")
        )

      view = open_automation(conn, "Slack")

      press(view, "#slack-add")
      assert_opened(view, "slack-form-title")
      press(view, "button[phx-click='slack_close_form']", "Cancel")
      assert_closed(view, "slack-add")

      press(view, "#slack-edit-#{integration.id}")
      assert_opened(view, "slack-form-title")

      view
      |> form("#slack-form", %{"slack" => %{"name" => "Renamed"}})
      |> render_submit()

      assert_closed(view, "slack-edit-#{integration.id}")
    end

    test "the Slack channel picker, by its button and by the OAuth redirect", %{
      conn: conn,
      user: user
    } do
      pending = insert(:slack_integration, user: user, channel_id: nil, channel_name: nil)

      {:ok, view, _html} = live(conn, ~p"/dashboard/automation?slack_pending=#{pending.id}")
      assert has_element?(view, "#slack-form-title")
      refute_push_event(view, "focus", %{})

      press(view, "button[phx-click='slack_close_form']", "Cancel")
      assert_closed(view, "slack-edit-#{pending.id}")

      press(view, "#slack-edit-#{pending.id}")
      assert_opened(view, "slack-form-title")
    end
  end
end
