defmodule TymeslotWeb.AdminLiveTest do
  use TymeslotWeb.ConnCase, async: false

  @moduletag :live
  @moduletag :auth
  @moduletag sync: :app_env

  import Phoenix.LiveViewTest
  import Tymeslot.Factory
  import Tymeslot.AppSettingsEnvHelpers
  import Tymeslot.AuthTestHelpers

  alias Phoenix.Flash
  alias Tymeslot.Analytics
  alias Tymeslot.AppSettings
  alias Tymeslot.Auth
  alias Tymeslot.Auth.AdminRoles
  alias Tymeslot.EmailSending
  alias TymeslotWeb.Helpers.ClientIP

  setup do
    # Under a downstream overlay, the endpoint routes through that overlay's
    # router by default. Point it at Core's router so the admin scope is
    # reachable for these tests: they cover Core behaviour, not an overlay's
    # lockdown, which has its own coverage.
    original_router = Application.get_env(:tymeslot, :router)
    Application.put_env(:tymeslot, :router, TymeslotWeb.Router)
    Application.put_env(:tymeslot, :enable_admin_ui, true)
    Application.put_env(:tymeslot, :registration_enabled, true)

    on_exit(fn ->
      if original_router,
        do: Application.put_env(:tymeslot, :router, original_router),
        else: Application.delete_env(:tymeslot, :router)

      Application.put_env(:tymeslot, :enable_admin_ui, true)
      Application.put_env(:tymeslot, :registration_enabled, true)
    end)

    :ok
  end

  describe "access control" do
    test "authenticated non-admin is redirected to /dashboard with a flash", %{conn: conn} do
      user = insert(:user, is_admin: false)
      conn = log_in_user(conn, user)

      conn = get(conn, ~p"/admin")
      assert redirected_to(conn) == ~p"/dashboard"
      assert Flash.get(conn.assigns.flash, :error) == "Admin access required."
    end

    test "unauthenticated request redirected to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: redirect_to}}} = live(conn, ~p"/admin")
      assert redirect_to =~ "/auth/login"
    end

    test "admin user can mount /admin and lands on the authentication tab", %{conn: conn} do
      admin = insert(:user, is_admin: true)
      conn = log_in_user(conn, admin)

      {:ok, _lv, html} = live(conn, ~p"/admin")

      assert html =~ "Admin"
      # The first tab's own sections, not another tab's.
      assert html =~ "Password authentication"
      assert html =~ "Bot protection on signup"
      refute html =~ "Booking analytics"
    end

    test "returns 404 when enable_admin_ui is false", %{conn: conn} do
      Application.put_env(:tymeslot, :enable_admin_ui, false)
      admin = insert(:user, is_admin: true)
      conn = log_in_user(conn, admin)

      conn = get(conn, ~p"/admin")
      assert conn.status == 404
    end

    test "open socket is redirected to /dashboard after actor's admin status is revoked", %{
      conn: conn
    } do
      admin_a = insert(:user, is_admin: true)
      admin_b = insert(:user, is_admin: true)
      target = insert(:user, is_admin: false)
      conn = log_in_user(conn, admin_a)

      {:ok, lv, _html} = live(conn, ~p"/admin/users")

      # Revoke admin_a's admin status via another admin (admin_b acting as the actor)
      {:ok, _demoted} = AdminRoles.demote(admin_b, admin_a.id)

      # Sending any event through the now-demoted socket must be halted and redirected
      assert {:error, {:redirect, %{to: redirect_to}}} =
               lv |> promote_button(target.id) |> render_click()

      assert redirect_to =~ "/dashboard"
    end

    test "live_patch between tabs is halted after the actor's admin status is revoked", %{
      conn: conn
    } do
      admin_a = insert(:user, is_admin: true)
      admin_b = insert(:user, is_admin: true)
      conn = log_in_user(conn, admin_a)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      # Revoke admin_a while their socket is still open.
      {:ok, _demoted} = AdminRoles.demote(admin_b, admin_a.id)

      # A live_patch to the users tab runs handle_params → load_data, which
      # would re-query admin-only data for the just-revoked admin unless the
      # per-params re-auth hook halts first.
      assert {:error, {:redirect, %{to: redirect_to}}} =
               render_patch(lv, ~p"/admin/users")

      assert redirect_to =~ "/dashboard"
    end
  end

  describe "settings tab" do
    setup %{conn: conn} do
      admin = insert(:user, is_admin: true)
      {:ok, conn: log_in_user(conn, admin), admin: admin}
    end

    test "clicking the Disabled tag persists and takes effect immediately", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      html =
        lv
        |> setting_tag(:registration_enabled, "false")
        |> render_click()

      assert Application.get_env(:tymeslot, :registration_enabled) == false
      assert %{registration_enabled: false} = AppSettings.get!()
      assert html =~ "Registration turned off."
      refute html =~ "Registration enabled disabled."
    end

    test "clicking the Enabled tag persists and takes effect immediately", %{conn: conn} do
      AppSettings.load!()
      {:ok, _settings} = AppSettings.update(%{registration_enabled: false})

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      html =
        lv
        |> setting_tag(:registration_enabled, "true")
        |> render_click()

      assert Application.get_env(:tymeslot, :registration_enabled) == true
      assert %{registration_enabled: true} = AppSettings.get!()
      assert html =~ "Registration turned on."
    end

    test "toggling booking analytics persists and flips Analytics.enabled?/0", %{conn: conn} do
      on_exit(fn -> Application.put_env(:tymeslot, :booking_analytics_enabled, true) end)

      {:ok, lv, _html} = live(conn, ~p"/admin/general")

      html =
        lv
        |> setting_tag(:booking_analytics_enabled, "false")
        |> render_click()

      assert Application.get_env(:tymeslot, :booking_analytics_enabled) == false
      assert %{booking_analytics_enabled: false} = AppSettings.get!()
      refute Analytics.enabled?()
      assert html =~ "Booking analytics turned off."
    end

    test "the admin email tab shows the custom sender setting and toggles it", %{conn: conn} do
      # A CUSTOM_SENDER_ENABLED exported in the shell reaches the test BEAM
      # through runtime.exs; start from the shipped default, unpinned.
      restore_app_settings_env(%{})
      unpin_setting(:custom_sender_enabled)
      Application.put_env(:tymeslot, :custom_sender_enabled, false)
      user = insert(:user)

      {:ok, lv, html} = live(conn, ~p"/admin/email")
      assert html =~ "Let users send booking emails from their own email server"
      assert html =~ "Off hides the option entirely."
      # Off by default: the Disabled tag is the active one.
      assert has_element?(
               lv,
               ~s|button[phx-value-key="custom_sender_enabled"][phx-value-enabled="false"][disabled]|
             )

      html = lv |> setting_tag(:custom_sender_enabled, "true") |> render_click()

      assert %{custom_sender_enabled: true} = AppSettings.get!()
      assert EmailSending.available?(user.id)
      assert html =~ "Users can now send booking emails from their own email server."

      lv |> setting_tag(:custom_sender_enabled, "false") |> render_click()

      assert %{custom_sender_enabled: false} = AppSettings.get!()
      refute EmailSending.available?(user.id)
    end

    test "the Google sending setting is off until an admin turns it on", %{conn: conn} do
      restore_app_settings_env(%{})
      unpin_setting(:custom_sender_google_enabled)
      Application.put_env(:tymeslot, :custom_sender_google_enabled, false)

      {:ok, lv, _html} = live(conn, ~p"/admin/email")

      assert has_element?(
               lv,
               ~s|button[phx-value-key="custom_sender_google_enabled"][phx-value-enabled="false"][disabled]|
             )

      html = lv |> setting_tag(:custom_sender_google_enabled, "true") |> render_click()

      assert %{custom_sender_google_enabled: true} = AppSettings.get!()
      assert Application.get_env(:tymeslot, :custom_sender_google_enabled) == true
      assert html =~ "Users can now connect a Google account for sending."
    end

    test "the Microsoft sending setting is off until an admin turns it on", %{conn: conn} do
      restore_app_settings_env(%{})
      unpin_setting(:custom_sender_microsoft_enabled)
      Application.put_env(:tymeslot, :custom_sender_microsoft_enabled, false)

      {:ok, lv, _html} = live(conn, ~p"/admin/email")

      assert has_element?(
               lv,
               ~s|button[phx-value-key="custom_sender_microsoft_enabled"][phx-value-enabled="false"][disabled]|
             )

      html = lv |> setting_tag(:custom_sender_microsoft_enabled, "true") |> render_click()

      assert %{custom_sender_microsoft_enabled: true} = AppSettings.get!()
      assert Application.get_env(:tymeslot, :custom_sender_microsoft_enabled) == true
      assert html =~ "Users can now connect a Microsoft account for sending."
    end

    test "the tag matching the effective value is disabled so re-clicks are no-ops", %{conn: conn} do
      AppSettings.load!()
      {:ok, _settings} = AppSettings.update(%{registration_enabled: false})

      {:ok, _lv, html} = live(conn, ~p"/admin/settings")

      # The Disabled tag is active because the effective value is false.
      assert html =~
               ~s(phx-value-key="registration_enabled" phx-value-enabled="false" disabled)
    end

    test "each setting row shows a description with a recommended value", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/admin/settings")

      assert html =~ "Allow new users to sign up"
      assert html =~ "Allow log-in with email and password"
      assert html =~ "Recommended: Enabled"
    end

    test "shows an info banner explaining that environment variables take precedence",
         %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/admin/settings")

      assert html =~
               "A setting fixed by an environment variable, such as REGISTRATION_ENABLED, is greyed out"
    end

    test "toggling registration off via the LiveView blocks public sign-ups", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      lv |> setting_tag(:registration_enabled, "false") |> render_click()

      # End-to-end: an admin's click in the UI propagates through to the
      # public registration entry point.
      assert {:error, :registration_disabled, _msg} =
               Auth.register_user(
                 %{"email" => "new@example.com"},
                 ClientIP.request_opts(%Plug.Conn{})
               )

      lv |> setting_tag(:registration_enabled, "true") |> render_click()

      refute match?(
               {:error, :registration_disabled, _ignored},
               Auth.register_user(
                 %{"email" => "new@example.com"},
                 ClientIP.request_opts(%Plug.Conn{})
               )
             )
    end

    test "Disabled tag for password auth is locked when an admin uses password auth",
         %{conn: conn} do
      # The setup admin has a password_hash, so disabling password auth would
      # lock them out. The toggle should be rendered as disabled upfront —
      # never relying on the after-click flash to communicate the block.
      # Force SSO off so the lockout guard isn't satisfied by a parallel auth
      # path — shell env (ENABLE_GOOGLE_AUTH etc.) can otherwise enable it.
      with_sso_disabled()

      {:ok, _lv, html} = live(conn, ~p"/admin/settings")

      assert html =~
               ~s(phx-value-key="password_auth_enabled" phx-value-enabled="false" aria-pressed="false" aria-disabled="true")

      assert html =~ "Cannot disable password authentication"
    end

    test "password sign-in stays on while the configured provider admits no admin",
         %{conn: conn} do
      # The setup admin has a password and no identity at the provider, whose
      # sign-in would refuse them: accounts are never matched by email.
      restore_app_settings_env(%{})
      enable_credentialed_oauth()

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(
               lv,
               ~s|button[phx-value-key="password_auth_enabled"][phx-value-enabled="false"]| <>
                 ~s|[aria-disabled="true"]|
             )

      assert has_element?(
               lv,
               "#setting-password_auth_enabled-false-lock-reason",
               "no admin could sign in without it"
             )

      render_click(lv, "set_setting", %{"key" => "password_auth_enabled", "enabled" => "false"})

      assert lv |> element("#app-flash-group-error") |> render() =~
               "no admin could sign in without it"

      assert AppSettings.get(:password_auth_enabled) == true
    end

    test "password sign-in can be switched off once an admin signs in with the provider",
         %{conn: conn} do
      restore_app_settings_env(%{})
      enable_credentialed_oauth()
      insert(:sso_user, is_admin: true)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")
      lv |> setting_tag(:password_auth_enabled, "false") |> render_click()

      assert AppSettings.get(:password_auth_enabled) == false
    end

    test "the bot-protection provider description names the reCAPTCHA keys",
         %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/admin/settings")

      assert html =~ "RECAPTCHA_SITE_KEY"
      assert html =~ "RECAPTCHA_SECRET_KEY"
    end

    test "submitting a valid score persists the value and takes effect immediately",
         %{conn: conn} do
      original_recaptcha = Application.get_env(:tymeslot, :recaptcha) || []
      on_exit(fn -> Application.put_env(:tymeslot, :recaptcha, original_recaptcha) end)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      html =
        render_submit(lv, "save_setting", %{
          "key" => "recaptcha_signup_min_score",
          "value" => "0.7"
        })

      assert html =~ "Signup min score updated."

      assert Keyword.get(Application.get_env(:tymeslot, :recaptcha), :signup_min_score) ==
               0.7
    end

    test "submitting an out-of-range score surfaces an inline error",
         %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      html =
        render_submit(lv, "save_setting", %{
          "key" => "recaptcha_booking_min_score",
          "value" => "2.0"
        })

      assert html =~ "between 0.0 and 1.0"
    end

    test "submitting a valid admin alert email persists the value",
         %{conn: conn} do
      original_admin_alert_email = Application.get_env(:tymeslot, :admin_alert_email)

      on_exit(fn ->
        if original_admin_alert_email == nil do
          Application.delete_env(:tymeslot, :admin_alert_email)
        else
          Application.put_env(:tymeslot, :admin_alert_email, original_admin_alert_email)
        end
      end)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      html =
        render_submit(lv, "save_setting", %{
          "key" => "admin_alert_email",
          "value" => "ops@example.com"
        })

      assert html =~ "Admin alert recipient updated."
      assert Application.get_env(:tymeslot, :admin_alert_email) == "ops@example.com"
    end

    test "submitting a malformed admin alert email surfaces an inline error",
         %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/email")

      render_submit(lv, "save_setting", %{
        "key" => "admin_alert_email",
        "value" => "not-an-email"
      })

      assert has_element?(lv, "#setting-error-admin_alert_email", "valid email address")
      assert has_element?(lv, "#setting-input-admin_alert_email[value='not-an-email']")
    end

    test "submitting a blank admin alert email clears the override",
         %{conn: conn} do
      {:ok, _settings} = AppSettings.update(%{admin_alert_email: "ops@example.com"})

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      render_submit(lv, "save_setting", %{"key" => "admin_alert_email", "value" => ""})

      assert %{admin_alert_email: nil} = AppSettings.get!()
    end

    test "toggling google_auth_enabled flows into the social_auth keyword list",
         %{conn: conn} do
      # Force a known starting state — shell env (ENABLE_GOOGLE_AUTH) can
      # otherwise enable the toggle at boot, making the "Enabled" button
      # render as disabled (since it matches the effective value).
      original_social_auth = Application.get_env(:tymeslot, :social_auth) || []
      on_exit(fn -> Application.put_env(:tymeslot, :social_auth, original_social_auth) end)

      Application.put_env(
        :tymeslot,
        :social_auth,
        Keyword.put(original_social_auth, :google_enabled, false)
      )

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      lv |> setting_tag(:google_auth_enabled, "true") |> render_click()

      assert Keyword.get(Application.get_env(:tymeslot, :social_auth), :google_enabled) == true
      assert %{google_auth_enabled: true} = AppSettings.get!()
    end

    test "stale set_setting event surfaces the lockout reason as a flash",
         %{conn: conn} do
      # In steady state the Disabled tag is rendered with `disabled`, so a real
      # browser can't fire this event. The server-side guard still has to hold
      # for the race where the lockout state changes between page render and
      # click — exercise it by firing the event directly.
      with_sso_disabled()
      original_password_auth = Application.get_env(:tymeslot, :password_auth_enabled)

      on_exit(fn ->
        if original_password_auth == nil do
          Application.delete_env(:tymeslot, :password_auth_enabled)
        else
          Application.put_env(:tymeslot, :password_auth_enabled, original_password_auth)
        end
      end)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      html =
        render_click(lv, "set_setting", %{"key" => "password_auth_enabled", "enabled" => "false"})

      assert html =~ "no admin could sign in without it"
      # The setting did not actually change.
      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
    end

    test "rejecting an SSO toggle surfaces the SSO lock reason, not the password one",
         %{conn: conn} do
      # Credentialed OIDC is the only usable path (password auth off), so
      # disabling it would lock everyone out. The rejection flash must use the
      # SSO-specific copy rather than the hardcoded password-auth message.
      original_social_auth = Application.get_env(:tymeslot, :social_auth)
      original_oauth = Application.get_env(:tymeslot, :oauth_provider)
      original_password = Application.get_env(:tymeslot, :password_auth_enabled)

      on_exit(fn ->
        restore_env(:social_auth, original_social_auth)
        restore_env(:oauth_provider, original_oauth)
        restore_env(:password_auth_enabled, original_password)
      end)

      Application.put_env(:tymeslot, :social_auth,
        google_enabled: false,
        github_enabled: false,
        oauth_enabled: true
      )

      Application.put_env(:tymeslot, :oauth_provider,
        client_id: "oidc-id",
        client_secret: "oidc-secret",
        authorize_url: "https://idp.example.com/authorize",
        token_url: "https://idp.example.com/token",
        userinfo_url: "https://idp.example.com/userinfo"
      )

      Application.put_env(:tymeslot, :password_auth_enabled, false)
      insert(:sso_user, is_admin: true)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      render_click(lv, "set_setting", %{"key" => "oauth_auth_enabled", "enabled" => "false"})

      # Scope the assertions to the flash itself: the static page always carries
      # the phrase "email and password" in the password-auth toggle description
      # and lock title, so only the flash region distinguishes which lock reason
      # was surfaced.
      flash = lv |> element("#app-flash-group-error") |> render()

      assert flash =~ "Cannot disable this login provider"
      refute flash =~ "email and password"
      # The toggle did not change.
      assert Keyword.get(Application.get_env(:tymeslot, :social_auth), :oauth_enabled) == true
    end
  end

  defp promote_button(lv, id) do
    element(lv, ~s|button[phx-click="request_promote"][phx-value-id="#{id}"]|)
  end

  defp setting_tag(lv, key, state) do
    element(
      lv,
      ~s|button[phx-click="set_setting"][phx-value-key="#{key}"][phx-value-enabled="#{state}"]|
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:tymeslot, key)
  defp restore_env(key, value), do: Application.put_env(:tymeslot, key, value)

  # Forces `:social_auth` to all-disabled and restores the original on exit.
  # Without this, shell vars like `ENABLE_GOOGLE_AUTH=true` leak through
  # runtime.exs into the test BEAM and confuse the "no usable auth path"
  # lockout guard for an admin who has an identity at such a provider.
  defp with_sso_disabled do
    original = Application.get_env(:tymeslot, :social_auth, [])
    on_exit(fn -> Application.put_env(:tymeslot, :social_auth, original) end)

    Application.put_env(:tymeslot, :social_auth,
      google_enabled: false,
      github_enabled: false,
      oauth_enabled: false
    )
  end
end
