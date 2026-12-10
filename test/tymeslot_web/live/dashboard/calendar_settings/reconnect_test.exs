defmodule TymeslotWeb.Dashboard.CalendarSettings.ReconnectTest do
  @moduledoc """
  Tests the Reconnect button on calendar cards in the calendar settings
  LiveComponent. For OAuth providers (Google, Outlook) its
  `reconnect_oauth` event starts the flow for that integration,
  sending `{:external_redirect, url}` to the parent LiveView, which
  then redirects the browser. For CalDAV-family providers the button
  targets `CaldavReconnectModal` directly via `show_reconnect`; that
  modal owns its own form state and lifecycle.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :live
  @moduletag :integrations
  @moduletag :calendar

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Outlook.OAuthHelper
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Shared.OAuth.State
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup :setup_dashboard_user

  describe "OAuth reconnect (Google)" do
    test "clicking Reconnect on a Google integration redirects to the Google OAuth URL",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          name: "Work Google",
          base_url: "https://www.googleapis.com/calendar/v3",
          is_active: true
        )

      expected_url = "https://accounts.google.com/o/oauth2/v2/auth?state=reconnect"

      expect(Tymeslot.GoogleOAuthHelperMock, :authorization_url, fn _user_id,
                                                                    _redirect_uri,
                                                                    _opts ->
        expected_url
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element(
        "button[phx-click='reconnect_oauth'][phx-value-id='#{integration.id}'][aria-label='Reconnect integration']"
      )
      |> render_click()

      assert_redirect(view, expected_url)
    end
  end

  describe "OAuth reconnect (Outlook)" do
    test "clicking Reconnect on an Outlook integration redirects to the Outlook OAuth URL",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          name: "Work Outlook",
          base_url: "https://graph.microsoft.com/v1.0",
          is_active: true
        )

      expected_url =
        "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=reconnect"

      expect(Tymeslot.OutlookOAuthHelperMock, :authorization_url, fn _user_id,
                                                                     _redirect_uri,
                                                                     _opts ->
        expected_url
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element(
        "button[phx-click='reconnect_oauth'][phx-value-id='#{integration.id}'][aria-label='Reconnect integration']"
      )
      |> render_click()

      assert_redirect(view, expected_url)
    end
  end

  describe "Outlook shared calendar access" do
    setup do
      with_scoped_config(:tymeslot,
        outlook_calendar_oauth_helper: OAuthHelper,
        outlook_oauth: [
          client_id: "outlook-client",
          client_secret: "outlook-secret",
          state_secret: "outlook-state-secret"
        ]
      )
    end

    test "an Outlook connection without shared access offers an upgrade", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          name: "Work Outlook",
          base_url: "https://graph.microsoft.com/v1.0",
          oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
          provider_account_email: "owner@example.com",
          is_active: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='upgrade_scope'][phx-value-id='#{integration.id}']")
      |> render_click()

      {url, _flash} = assert_redirect(view)
      uri = URI.parse(url)
      query = URI.decode_query(uri.query)

      assert "#{uri.scheme}://#{uri.host}#{uri.path}" ==
               "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"

      assert query["scope"] == MicrosoftConfig.calendar_scope()
      assert query["login_hint"] == "owner@example.com"

      assert {:ok, %{integration_id: integration_id, scope: state_scope}} =
               State.verify(query["state"], :microsoft, user.id)

      assert integration_id == integration.id
      assert state_scope == MicrosoftConfig.calendar_scope()
    end

    # Repairing a connection must not depend on consent to something new: an
    # organisation that requires an administrator to approve shared calendars
    # would leave it unrepairable.
    test "reconnecting a connection without shared access asks for nothing new", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          base_url: "https://graph.microsoft.com/v1.0",
          oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
          provider_account_email: "owner@example.com",
          needs_reauth: true
        )

      query = reconnect(conn, integration)

      assert query["scope"] == MicrosoftConfig.scope()
      refute query["scope"] =~ "Calendars.ReadWrite.Shared"
      assert query["login_hint"] == "owner@example.com"

      assert {:ok, %{integration_id: integration_id}} =
               State.verify(query["state"], :microsoft, user.id)

      assert integration_id == integration.id
    end

    test "reconnecting a connection with shared access keeps it", %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "outlook",
          base_url: "https://graph.microsoft.com/v1.0",
          oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared offline_access"
        )

      assert reconnect(conn, integration)["scope"] == MicrosoftConfig.calendar_scope()
    end

    test "an Outlook connection with shared access offers no upgrade", %{conn: conn, user: user} do
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        name: "Work Outlook",
        base_url: "https://graph.microsoft.com/v1.0",
        oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared offline_access",
        is_active: true
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      assert has_element?(view, "button[aria-label='Reconnect integration']")
      refute has_element?(view, "button[phx-click='upgrade_scope']")
    end

    # Microsoft never grants a personal account the shared-calendars scope.
    test "a personal Microsoft account offers no upgrade", %{conn: conn, user: user} do
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        name: "Personal Outlook",
        base_url: "https://graph.microsoft.com/v1.0",
        oauth_scope: "https://graph.microsoft.com/Calendars.ReadWrite offline_access",
        provider_tenant_id: "9188040d-6c67-4c5b-b112-36a304b66dad",
        is_active: true
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      assert has_element?(view, "button[aria-label='Reconnect integration']")
      refute has_element?(view, "button[phx-click='upgrade_scope']")
    end
  end

  describe "CalDAV reconnect error paths" do
    test "flashes an error when the supplied id cannot be parsed as an integer", %{
      conn: conn,
      user: user
    } do
      # Insert a valid CalDAV integration so the Reconnect button exists
      # in the DOM. We then override phx-value-id with a non-integer to
      # drive the modal's `parse_int/1` `:error` branch — simulating a
      # tampered client payload that must surface a flash, not crash.
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          name: "My CalDAV",
          base_url: "https://caldav.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          is_active: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click(%{"id" => "abc"})

      assert render(view) =~ "Invalid calendar ID"
    end

    test "flashes an error when the id belongs to a different user", %{
      conn: conn,
      user: user
    } do
      # Another user with an integration whose id we hand to the current
      # user's session. `Calendar.get_integration/2` scopes by user, so
      # it returns `{:error, :not_found}` — the modal must surface the
      # corresponding flash rather than open with someone else's data.
      other_user = insert(:user, onboarding_completed_at: DateTime.utc_now())
      insert(:profile, user: other_user)

      other_integration =
        insert(:calendar_integration,
          user: other_user,
          provider: "caldav",
          name: "Someone Else's",
          base_url: "https://caldav.example.com",
          username_encrypted: Encryption.encrypt("bob"),
          password_encrypted: Encryption.encrypt("secret"),
          is_active: true
        )

      own_integration =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          name: "Mine",
          base_url: "https://caldav.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("secret"),
          is_active: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{own_integration.id}']")
      |> render_click(%{"id" => to_string(other_integration.id)})

      assert render(view) =~ "Integration not found"
    end
  end

  describe "CalDAV reconnect modal (password-only path)" do
    test "clicking Reconnect on a CalDAV integration opens the modal with prefilled url + username",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My CalDAV",
          provider: "caldav",
          base_url: "https://caldav.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/calendars/alice/default/"],
          provider_account_id: "https://caldav.example.com||alice",
          is_active: true,
          needs_reauth: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # A needs_reauth integration surfaces its Reconnect control on the
      # collapsed header, so click it without expanding the row.
      html =
        view
        |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
        |> render_click()

      assert html =~ "Reconnect My CalDAV"
      assert html =~ "https://caldav.example.com"
      assert html =~ "alice"
      refute html =~ ~s(name="reconnect[password]" value="oldpass")
    end

    test "the server URL field accepts an address typed without its scheme, as the video one does",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My CalDAV",
          provider: "caldav",
          base_url: "https://caldav.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          is_active: true,
          needs_reauth: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      html =
        view
        |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
        |> render_click()

      assert has_element?(view, "input#reconnect_url[type='url'][phx-hook='ServerUrlField']")

      assert html =~
               "Enter a full address starting with https://, for example https://cloud.example.com"
    end
  end

  describe "CalDAV reconnect modal (Nextcloud app password guidance)" do
    test "the Nextcloud modal asks for an app password and says where to create one",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My Nextcloud",
          provider: "nextcloud",
          base_url: "https://cloud.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/remote.php/dav/calendars/alice/personal/"],
          provider_account_id: "https://cloud.example.com||alice",
          is_active: true,
          needs_reauth: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      html =
        view
        |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
        |> render_click()

      assert html =~ "Create an app password in Nextcloud under"
      assert html =~ "Personal settings → Security"
      assert html =~ "App password"
      refute html =~ "Password / App Password"
    end

    test "a generic CalDAV modal keeps the neutral password label and shows no guidance",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My Radicale",
          provider: "radicale",
          base_url: "https://radicale.example.com",
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/alice/default/"],
          provider_account_id: "https://radicale.example.com||alice",
          is_active: true,
          needs_reauth: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      html =
        view
        |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
        |> render_click()

      assert html =~ "Password / App Password"
      refute html =~ "Create an app password in Nextcloud under"
    end
  end

  # Reconnecting is where an iCloud user most needs the app-specific password
  # guidance: the usual reason they are here is that the old one was revoked.
  describe "CalDAV reconnect modal (iCloud app-specific password guidance)" do
    test "the iCloud modal says where to make a new app-specific password and why",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My iCloud",
          provider: "apple",
          base_url: "https://caldav.icloud.com",
          username_encrypted: Encryption.encrypt("alice@icloud.com"),
          password_encrypted: Encryption.encrypt("revoked"),
          calendar_paths: ["/123/calendars/home/"],
          provider_account_id: "https://caldav.icloud.com||alice@icloud.com",
          is_active: true,
          needs_reauth: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      assert has_element?(
               view,
               "#caldav-reconnect-credentials-form a[href='https://appleid.apple.com']"
             )

      assert view |> element("#caldav-reconnect-credentials-form") |> render() =~
               "the old one will not work again: generate a new one"
    end
  end

  describe "CalDAV reconnect modal (mailbox.org URL is locked)" do
    test "the URL field is disabled and pinned to https://dav.mailbox.org",
         %{conn: conn, user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My mailbox.org",
          provider: "mailbox_org",
          base_url: "https://dav.mailbox.org",
          username_encrypted: Encryption.encrypt("alice@mailbox.org"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/caldav/abc123/"],
          provider_account_id: "https://dav.mailbox.org||alice@mailbox.org",
          is_active: true,
          needs_reauth: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # A needs_reauth integration surfaces its Reconnect control on the
      # collapsed header, so click it without expanding the row.
      html =
        view
        |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
        |> render_click()

      doc = Floki.parse_document!(html)

      hidden_url =
        Floki.find(doc, ~s|input[type="hidden"][name="reconnect[url]"]|)

      assert hidden_url != [], "expected a hidden reconnect[url] input for the locked field"
      assert Floki.attribute(hidden_url, "value") == ["https://dav.mailbox.org"]

      disabled_input =
        Floki.find(doc, ~s|input[type="text"][value="https://dav.mailbox.org"][disabled]|)

      assert disabled_input != [],
             "expected a disabled, greyed-out URL input for mailbox.org reconnect"

      # The editable URL input from the non-locked branch must not be rendered.
      refute Floki.find(doc, ~s|input[type="url"][name="reconnect[url]"]|) != []
    end
  end

  defp reconnect(conn, integration) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    view
    |> element("button[phx-click='reconnect_oauth'][phx-value-id='#{integration.id}']")
    |> render_click()

    {url, _flash} = assert_redirect(view)
    url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  end
end
