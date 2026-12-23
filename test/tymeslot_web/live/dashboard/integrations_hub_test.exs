defmodule TymeslotWeb.Dashboard.IntegrationsHubTest do
  use TymeslotWeb.LiveCase, async: true
  @moduletag :utils

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Integrations.Video.RoomCreationErrorQueries
  alias Tymeslot.Repo

  setup :setup_dashboard_user

  # Persists an `unhealthy` health-state row for an active integration, the
  # shape `HealthCheck.health_states_for_user/1` (and therefore the hub banner) reads.
  defp mark_unhealthy(user, integration_id, type) do
    %IntegrationHealthStateSchema{}
    |> IntegrationHealthStateSchema.changeset(%{
      integration_type: type,
      integration_id: integration_id,
      user_id: user.id,
      status: :unhealthy
    })
    |> Repo.insert!()
  end

  describe "Integrations hub" do
    test "renders the integrations hub with tab labels", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      assert html =~ "Integrations"
      # Tab labels rendered as patch links by the integrations tab nav.
      assert html =~ "Calendars"
      assert html =~ "Video"
      assert html =~ ~s(href="/dashboard/integrations?tab=calendars")
      assert html =~ ~s(href="/dashboard/integrations?tab=video")
    end

    test "marks the active tab link, and only it, as the current page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      # The tabs are links to their own URLs, so the active one is the current
      # page rather than a selected tab.
      assert has_element?(view, "#integrations-tabs-tab-video[aria-current='page']")
      refute has_element?(view, "#integrations-tabs-tab-calendars[aria-current]")
    end

    test "defaults the active tab to calendars", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      assert html =~ ~s(data-tab-panel="calendars")
    end

    test "reads the active tab from the tab query param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=video")

      assert html =~ ~s(data-tab-panel="video")
    end

    test "the active tab exposes a Connect button that opens the provider picker",
         %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      # The default tab is Calendars; its Connect button opens the picker.
      assert html =~ "Connect a calendar"
      assert html =~ ~s(phx-click="show_picker")
    end

    test "with nothing connected, offers the connect button once, in the empty state",
         %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      assert buttons_labelled(html, "Connect a calendar") == 1

      assert has_element?(
               view,
               "[data-testid='calendars-empty'] button[phx-click='show_picker']",
               "Connect a calendar"
             )
    end

    test "once connected, offers the connect button in the header", %{conn: conn, user: user} do
      insert(:calendar_integration, user: user, provider: "google", is_active: true)

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      assert buttons_labelled(html, "Connect a calendar") == 1
      refute has_element?(view, "[data-testid='calendars-empty']")
    end
  end

  describe "attention banner and tab summary" do
    test "renders no attention banner when every integration is healthy",
         %{conn: conn, user: user} do
      insert(:calendar_integration, user: user, is_active: true, needs_reauth: false)

      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations")

      # No aggregated banner and no coloured status dots on the tabs.
      refute html =~ "needs attention"
      refute html =~ "bg-amber-500"
      refute html =~ "bg-red-500"
    end

    test "surfaces a calendar the system paused, with what it does to the booking page",
         %{conn: conn, user: user} do
      paused_at = DateTime.utc_now(:second)

      insert(:calendar_integration, user: user, name: "Work", paused_by_system_at: paused_at)

      insert(:calendar_integration,
        user: user,
        name: "Office",
        provider: "exchange",
        paused_by_system_at: paused_at
      )

      insert(:calendar_integration, user: user, name: "Old", is_active: false)

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # The banner counts both and names the first; "Old", switched off by its
      # owner, is not among them.
      assert html =~ "2 connections need attention"
      assert html =~ "Office is paused after repeated failures."

      html = render(view)
      assert html =~ "so your booking page offers no times. Reconnect it to resume"
      assert html =~ "Only the events already known from it block times."
    end

    test "surfaces an unhealthy calendar with a banner, a jump link and a tab dot",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration, user: user, name: "Work Google", is_active: true)

      mark_unhealthy(user, integration.id, :calendar)

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations")

      # The aggregated banner names the integration and links to the tab.
      assert html =~ "1 connection needs attention"
      assert html =~ "Work Google stopped syncing."
      assert html =~ ~s(href="/dashboard/integrations?tab=calendars")
      assert html =~ "Review"

      # The Calendars tab carries the amber warning dot.
      assert has_element?(view, "span.bg-amber-500")
    end

    # The credentials still work, so the integration classifies as healthy and
    # nothing else in the dashboard says the provider is refusing every room.
    test "surfaces a video server refusing to create rooms, and drops it once it stops",
         %{conn: conn, user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "nextcloud_talk",
          name: "Team Talk",
          is_active: true,
          room_creation_error: :conversation_creation_restricted
        )

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations")

      assert html =~ "1 connection needs attention"
      assert html =~ "Team Talk: new bookings get no video link."
      assert has_element?(view, "a[href='/dashboard/integrations?tab=video']", "Review")
      assert has_element?(view, "span.bg-amber-500")

      RoomCreationErrorQueries.clear(integration.id)

      {:ok, cleared_view, cleared_html} = live(conn, ~p"/dashboard/integrations")

      refute cleared_html =~ "needs attention"
      refute has_element?(cleared_view, "span.bg-amber-500")
    end

    test "surfaces a custom video link whose placeholder is invalid",
         %{conn: conn, user: user} do
      insert(:video_integration,
        user: user,
        provider: "custom",
        base_url: nil,
        custom_meeting_url: "https://meet.example.com/{meeting_id}"
      )

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations")

      assert html =~ "1 connection needs attention - The meeting link placeholder is invalid"
      assert has_element?(view, "a[href='/dashboard/integrations?tab=video']", "Review")
      assert has_element?(view, "span.bg-amber-500")
    end

    test "shows the connected-calendar count on the Calendars tab",
         %{conn: conn, user: user} do
      insert(:calendar_integration, user: user, is_active: true)
      insert(:calendar_integration, user: user, is_active: true)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations")

      # The count pill inside the Calendars tab link reads "2".
      assert has_element?(view, "#integrations-tabs-tab-calendars span", "2")
    end
  end

  describe "calendars tab" do
    test "renders a connected calendar with its summary and Manage calendars action",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          name: "Work Google",
          is_active: true,
          provider_account_email: "me@gmail.com",
          calendar_list: [%{"id" => "cal-1", "name" => "Team Sync", "selected" => true}]
        )

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # The nested calendar settings component renders the integration's
      # title and one-line summary (which includes the account email).
      assert html =~ "Work Google"
      assert html =~ "me@gmail.com"

      # The calendar chip grid moved into the selection modal; it is not in the
      # row until Manage calendars opens it.
      refute html =~ "Team Sync"

      view
      |> element("button[phx-click='manage_calendars'][phx-value-id='#{integration.id}']")
      |> render_click()

      assert render(view) =~ "Team Sync"
    end

    test "lists every CalDAV preset in the provider picker (no reveal needed)",
         %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # Every provider — including the CalDAV presets that used to be folded —
      # is present in the always-rendered picker modal.
      for provider <- ~w(apple nextcloud zimbra radicale baikal mailbox_org caldav) do
        assert html =~ ~s(phx-value-provider="#{provider}")
      end
    end
  end

  describe "video tab" do
    test "renders a connected video integration with its summary and always-visible actions",
         %{conn: conn, user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "mirotalk",
          name: "Team Room",
          is_active: true,
          base_url: "https://meet.myserver.com:8443/talk"
        )

      {:ok, view, html} = live(conn, ~p"/dashboard/integrations?tab=video")

      # The nested video settings component renders the integration title, the
      # self-hosted type tag, and a one-line summary naming the server down to
      # its port and path — two instances behind one host are different
      # accounts, so the row has to tell them apart.
      assert html =~ "Team Room"
      assert html =~ "meet.myserver.com:8443/talk"
      assert html =~ "self-hosted"

      # The row is flat: the edit and delete controls are visible immediately,
      # with no expand step.
      assert has_element?(
               view,
               "button[phx-value-id='#{integration.id}'][phx-target='#delete-video-modal']"
             )

      assert has_element?(
               view,
               "button[phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
             )
    end
  end

  defp buttons_labelled(html, label) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button")
    |> Enum.count(&(LazyHTML.text(&1) =~ label))
  end
end
