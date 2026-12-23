defmodule TymeslotWeb.Dashboard.ConfirmIdentityTest do
  @moduledoc """
  Journeys through the recent sign-in guard on the dashboard: a host whose
  sign-in is no longer recent is refused a sending or connection change,
  is asked to confirm who they are, and can then make it.

  Each refusal is driven by aging the session after the form opened, so the
  context's own check is what refuses, not the dialog the page opens first.
  A change refused inside a dialog of its own hides that dialog while the
  confirmation is open, so the two never stack, and is made again once
  confirmed.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :auth
  @moduletag :security
  @moduletag :integrations
  @moduletag :live

  import Mox
  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.EmailSendingTestHelpers, only: [setup_custom_sender_dashboard_user: 1]
  import Tymeslot.Factory

  import Tymeslot.Test.OAuthProviderStub,
    only: [authorise_params: 1, setup_providers: 1, stub_google: 1]

  alias Tymeslot.EmailSending
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  @password "Password123!"
  @dialog "#confirm-identity-modal"
  @confirmed "Thanks, that&#39;s confirmed. You can now make your change."

  defp confirm(view, password \\ @password) do
    view
    |> form("#confirm-identity-form", confirm_identity: %{password: password})
    |> render_submit()
  end

  defp cancel(view),
    do: view |> element("#confirm-identity-modal button", "Cancel") |> render_click()

  # Whether the dialog of that id is on screen, rather than hidden but kept.
  defp shown?(view, id), do: has_element?(view, "##{id}[style*='display: flex']")

  describe "the SMTP sender" do
    setup :setup_custom_sender_dashboard_user

    setup do
      with_scoped_config(:tymeslot, :custom_sender_enabled, true)
      :ok
    end

    test "a lapsed sign-in is refused, confirmed with the password, then let through",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
      view |> element("#use-custom-smtp") |> render_click()
      refute has_element?(view, @dialog)

      age_sessions(user)

      view
      |> form("#user-smtp-form",
        smtp: %{
          "host" => "smtp.example.com",
          "security" => "starttls",
          "username" => "lapsed-account",
          "password" => "lapsed-secret",
          "from_address" => "bookings@example.com",
          "from_name" => "Appointments"
        }
      )
      |> render_submit()

      render_async(view, 5_000)

      assert has_element?(view, @dialog, "Confirm it's you")
      assert has_element?(view, "#smtp-error", "Nothing was changed.")
      assert {:error, :not_found} = EmailSending.get_settings(user)

      assert confirm(view, "not-my-password") =~ "Current password is incorrect"
      assert has_element?(view, @dialog)

      confirm(view)
      refute has_element?(view, @dialog)
      wait_until(fn -> render(view) =~ @confirmed end)
    end

    test "asks before setup opens when the sign-in has already lapsed, and opens once confirmed",
         %{conn: conn, user: user} do
      age_sessions(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

      view |> element("#use-custom-smtp") |> render_click()

      assert has_element?(view, @dialog)
      assert has_element?(view, "#use-custom-smtp[aria-checked='false']")
      refute has_element?(view, "#user-smtp-form")

      confirm(view)
      refute has_element?(view, @dialog)

      view |> element("#use-custom-smtp") |> render_click()
      assert has_element?(view, "#use-custom-smtp[aria-checked='true']")
      assert has_element?(view, "#user-smtp-form")
    end

    test "wrong passwords are rate-limited in the dialog", %{conn: conn, user: user} do
      age_sessions(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
      view |> element("#use-custom-smtp") |> render_click()
      assert has_element?(view, @dialog)

      for _attempt <- 1..5, do: confirm(view, "not-my-password")

      assert confirm(view) =~ "password confirmations"
      assert has_element?(view, @dialog)
    end
  end

  describe "a calendar subscription" do
    setup :setup_dashboard_user

    @feed_url "https://calendar.example.com/feeds/lapsed.ics"
    @ics "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Example//EN\r\nEND:VCALENDAR\r\n"

    defp submit_feed(view) do
      view
      |> form("#calendar-subscription-form", %{
        "integration" => %{"name" => "Lapsed feed", "url" => @feed_url}
      })
      |> render_submit()

      render_async(view, 5_000)
    end

    test "is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user} do
      stub(Tymeslot.HTTPClientMock, :get, fn _url, _headers, _opts ->
        {:ok, %Req.Response{status: 200, body: @ics, headers: %{}}}
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='ics_url']")
      |> render_click()

      age_sessions(user)
      submit_feed(view)

      assert has_element?(view, @dialog)
      refute shown?(view, "calendar-provider-picker-modal")
      refute Repo.get_by(CalendarIntegrationSchema, user_id: user.id)

      confirm(view)
      render_async(view, 5_000)

      refute has_element?(view, @dialog)
      refute shown?(view, "calendar-provider-picker-modal")

      assert %CalendarIntegrationSchema{provider: "ics_url"} =
               Repo.get_by(CalendarIntegrationSchema, user_id: user.id)
    end

    test "comes back with what was typed when the confirmation is cancelled",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='ics_url']")
      |> render_click()

      age_sessions(user)
      submit_feed(view)
      refute shown?(view, "calendar-provider-picker-modal")

      cancel(view)

      refute has_element?(view, @dialog)
      assert shown?(view, "calendar-provider-picker-modal")
      assert has_element?(view, "#calendar-subscription-form input[value='#{@feed_url}']")
      refute Repo.get_by(CalendarIntegrationSchema, user_id: user.id)
    end

    test "asks before the form opens when the sign-in has already lapsed",
         %{conn: conn, user: user} do
      age_sessions(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='ics_url']")
      |> render_click()

      assert has_element?(view, @dialog)
      refute has_element?(view, "#calendar-subscription-form")
    end
  end

  describe "a custom video link" do
    setup :setup_dashboard_user

    defp submit_link(view) do
      view
      |> form("#custom-video-config-modal form", %{
        "integration" => %{
          "name" => "Lapsed room",
          "custom_meeting_url" => "https://meet.example.com/lapsed-room"
        }
      })
      |> render_submit()
    end

    test "is refused while the sign-in has lapsed, and saved once confirmed",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element("button[phx-click='setup_provider'][phx-value-provider='custom']")
      |> render_click()

      age_sessions(user)
      submit_link(view)

      assert has_element?(view, @dialog)
      refute shown?(view, "video-provider-picker-modal")
      refute Repo.get_by(VideoIntegrationSchema, user_id: user.id)

      confirm(view)

      refute has_element?(view, @dialog)
      refute shown?(view, "video-provider-picker-modal")

      assert %VideoIntegrationSchema{custom_meeting_url: "https://meet.example.com/lapsed-room"} =
               Repo.get_by(VideoIntegrationSchema, user_id: user.id)
    end
  end

  describe "editing a video link" do
    setup :setup_dashboard_user

    defp submit_edit(view) do
      view
      |> form("#edit-video-integration-form", %{
        "integration" => %{
          "name" => "Room",
          "custom_meeting_url" => "https://meet.example.com/new-room"
        }
      })
      |> render_submit()
    end

    test "hides the edit dialog while confirming, brings it back on cancel, and saves once confirmed",
         %{conn: conn, user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "custom",
          name: "Room",
          custom_meeting_url: "https://meet.example.com/old-room",
          is_active: true
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      view
      |> element(
        "button[phx-click='show'][phx-value-id='#{integration.id}'][phx-target='#edit-video-modal']"
      )
      |> render_click()

      age_sessions(user)
      submit_edit(view)

      assert has_element?(view, @dialog)
      refute shown?(view, "edit-video-modal-modal")

      cancel(view)

      refute has_element?(view, @dialog)
      assert shown?(view, "edit-video-modal-modal")

      assert has_element?(
               view,
               "#edit_custom_meeting_url[value='https://meet.example.com/new-room']"
             )

      submit_edit(view)
      confirm(view)

      refute has_element?(view, @dialog)
      refute shown?(view, "edit-video-modal-modal")

      assert Repo.get!(VideoIntegrationSchema, integration.id).custom_meeting_url ==
               "https://meet.example.com/new-room"
    end
  end

  describe "reconnecting a CalDAV calendar" do
    setup :setup_dashboard_user

    defp submit_reconnect(view) do
      view
      |> form("#caldav-reconnect-credentials-form", %{
        "reconnect" => %{
          "url" => "https://dav.example.org/remote.php/dav",
          "username" => "bob",
          "password" => "new-secret"
        }
      })
      |> render_submit()

      render_async(view, 5_000)
    end

    test "steps aside while confirming, keeps what was typed, and tries it once confirmed",
         %{conn: conn, user: user} do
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

      test_pid = self()

      stub(Tymeslot.HTTPClientMock, :request, fn _method, url, _body, _headers, _opts ->
        send(test_pid, {:probed, url})
        {:ok, %Req.Response{status: 401, body: ""}}
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      age_sessions(user)
      submit_reconnect(view)

      assert has_element?(view, @dialog)
      refute has_element?(view, "#caldav-reconnect-modal-modal")
      refute_received {:probed, _url}

      cancel(view)

      refute has_element?(view, @dialog)
      assert has_element?(view, "#reconnect_username[value='bob']")
      assert has_element?(view, "#reconnect_password[value='new-secret']")

      submit_reconnect(view)
      confirm(view)
      render_async(view, 5_000)

      refute has_element?(view, @dialog)
      assert_received {:probed, "https://dav.example.org" <> _path}
      assert has_element?(view, "#caldav-reconnect-modal-modal")
      assert has_element?(view, "#reconnect_username[value='bob']")
    end
  end

  describe "connecting a Google calendar from the picker" do
    setup :setup_dashboard_user

    test "hides the picker while confirming, and goes to Google once confirmed",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")
      view |> element("button[phx-click='show_picker']") |> render_click()
      assert shown?(view, "calendar-provider-picker-modal")

      age_sessions(user)

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='google']")
      |> render_click()

      assert has_element?(view, @dialog)
      refute shown?(view, "calendar-provider-picker-modal")

      expect(Tymeslot.GoogleOAuthHelperMock, :authorization_url, fn _uid, _uri, _opts ->
        "https://accounts.google.com/o/oauth2/v2/auth"
      end)

      confirm(view)
      assert_redirect(view, "https://accounts.google.com/o/oauth2/v2/auth")
    end
  end

  describe "reconnecting a video account" do
    setup :setup_dashboard_user

    test "is refused while the sign-in has lapsed, and goes to the provider once confirmed",
         %{conn: conn, user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "zoom",
          is_active: true,
          needs_reauth: true,
          provider_account_id: nil
        )

      reconnect = "button[phx-click='reconnect_integration'][phx-value-id='#{integration.id}']"
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

      age_sessions(user)
      view |> element(reconnect) |> render_click()

      assert has_element?(view, @dialog, "Confirm it's you")

      confirm(view)

      expect(Tymeslot.ZoomOAuthHelperMock, :authorization_url, fn _uid, _uri, _opts ->
        "https://zoom.us/oauth/authorize"
      end)

      view |> element(reconnect) |> render_click()
      assert_redirect(view, "https://zoom.us/oauth/authorize")
    end
  end

  describe "an account without a password" do
    setup %{conn: conn} do
      with_scoped_config(:tymeslot, :social_auth, google_enabled: true, github_enabled: false)

      user =
        insert(:user,
          password_hash: nil,
          provider: "google",
          google_user_id: "google-lapsed-host",
          onboarding_completed_at: DateTime.utc_now()
        )

      insert(:profile, user: user)
      conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
      {:ok, conn: conn, user: user}
    end

    test "is sent to sign in again with its provider, back to the same page",
         %{conn: conn, user: user} do
      age_sessions(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")
      view |> element("button[phx-click='show_picker']") |> render_click()

      assert has_element?(
               view,
               ~s{#{@dialog} a[data-testid="confirm-identity-google"][href="/auth/google?redirect_to=%2Fdashboard%2Fintegrations%3Ftab%3Dvideo"]},
               "Sign in again with Google"
             )

      refute has_element?(view, "#confirm-identity-form")
    end

    test "the provider route keeps that page for the way back", %{conn: conn} do
      conn = get(conn, "/auth/google?redirect_to=%2Fdashboard%2Fintegrations%3Ftab%3Dvideo")

      assert %{"path" => "/dashboard/integrations?tab=video"} = get_session(conn, "return_to")
    end

    test "is told only the operator can help once that provider is switched off",
         %{conn: conn, user: user} do
      with_scoped_config(:tymeslot, :social_auth, google_enabled: false, github_enabled: false)
      age_sessions(user)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")
      view |> element("button[phx-click='show_picker']") |> render_click()

      assert has_element?(view, @dialog, "has been switched off")
      assert has_element?(view, @dialog, "Only the operator of this Tymeslot instance can help")
      refute has_element?(view, @dialog, "Forgot password")
      refute has_element?(view, ~s{#{@dialog} a[href^="/auth/"]})
      refute has_element?(view, "#confirm-identity-form")
    end

    test "signing in again with the provider brings it back to the page, free to make the change",
         %{conn: conn, user: user} do
      setup_providers(%{})

      stub_google(%{
        "id" => "google-lapsed-host",
        "email" => user.email,
        "verified_email" => true
      })

      age_sessions(user)

      start = get(conn, "/auth/google?redirect_to=%2Fdashboard%2Fintegrations%3Ftab%3Dvideo")
      %{"state" => state} = start |> redirected_to(302) |> authorise_params()

      back =
        start
        |> recycle()
        |> get("/auth/google/callback", %{"code" => "provider-code", "state" => state})

      assert redirected_to(back) == "/dashboard/integrations?tab=video"

      {:ok, view, _html} = back |> recycle() |> live(~p"/dashboard/integrations?tab=video")
      view |> element("button[phx-click='show_picker']") |> render_click()

      refute has_element?(view, @dialog)
      assert shown?(view, "video-provider-picker-modal")
    end
  end
end
