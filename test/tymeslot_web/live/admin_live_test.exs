defmodule TymeslotWeb.AdminLiveTest do
  use TymeslotWeb.ConnCase, async: false

  @moduletag :live
  @moduletag :auth

  import Phoenix.LiveViewTest
  import Tymeslot.Factory
  import Tymeslot.AppSettingsEnvHelpers, only: [without_config_baseline: 1]
  import Tymeslot.AuthTestHelpers
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.ConfigTestHelpers, only: [setup_config: 3]
  import Tymeslot.Test.RecaptchaKeys, only: [delete_recaptcha_keys: 0, put_booking_toggle_var: 1]

  alias Phoenix.Flash
  alias Tymeslot.Analytics
  alias Tymeslot.AppSettings
  alias Tymeslot.Auth
  alias Tymeslot.Auth.AdminRoles
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias TymeslotWeb.BookingDriver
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
      assert {:error, {:live_redirect, %{to: redirect_to}}} =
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
      assert {:error, {:live_redirect, %{to: redirect_to}}} =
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

      assert html =~ "at least one admin signs in with email and password"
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
        client_secret: "oidc-secret"
      )

      Application.put_env(:tymeslot, :password_auth_enabled, false)

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      render_click(lv, "set_setting", %{"key" => "oauth_auth_enabled", "enabled" => "false"})

      # Scope the assertions to the flash itself: the static page always carries
      # the phrase "email and password" in the password-auth toggle description
      # and lock title, so only the flash region distinguishes which lock reason
      # was surfaced.
      flash = lv |> element("#app-flash-group-error") |> render()

      assert flash =~ "only working sign-in path"
      refute flash =~ "email and password"
      # The toggle did not change.
      assert Keyword.get(Application.get_env(:tymeslot, :social_auth), :oauth_enabled) == true
    end
  end

  describe "bot protection settings" do
    setup %{conn: conn} do
      admin = insert(:user, is_admin: true)
      setup_config(:tymeslot, :captcha, provider: "none")
      {:ok, conn: log_in_user(conn, admin)}
    end

    test "choosing ALTCHA in the admin panel switches the booking form",
         %{conn: conn} = tags do
      Mox.set_mox_from_context(tags)
      AvailabilityCache.clear_all()

      Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user, _from, _to ->
        {:ok, []}
      end)

      Mox.stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
        {:error, :no_integration}
      end)

      {:ok, _settings} = AppSettings.update(%{captcha_booking_enabled: true})
      %{profile: profile} = seed_booking_account("1", "altcha-switch", "Etc/UTC")

      refute booking_form_html(profile) =~ "altcha-widget"

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      # A browser sends a button's native `value` (here "") in place of any
      # `phx-value-value`, which LiveViewTest does not reproduce: the choice
      # must travel under another name.
      refute has_element?(lv, "#admin-setting-captcha_provider-altcha[phx-value-value]")

      lv |> element("#admin-setting-captcha_provider-altcha") |> render_click()

      assert AppSettings.get(:captcha_provider) == "altcha"
      assert booking_form_html(profile) =~ "<altcha-widget"
    end

    test "the provider row explains a computed default", %{conn: conn} do
      setup_config(:tymeslot, :captcha, [])
      without_config_baseline(:captcha_provider)
      delete_recaptcha_keys()

      {:ok, lv, html} = live(conn, ~p"/admin/settings")

      assert html =~ "Default: ALTCHA, because no reCAPTCHA keys are set."
      assert has_element?(lv, ~s|#admin-setting-captcha_provider-altcha[aria-pressed="true"]|)
    end

    test "the provider row explains a default of Off on an upgrade without keys", %{conn: conn} do
      setup_config(:tymeslot, :captcha, booking_enabled: true)
      without_config_baseline(:captcha_provider)
      delete_recaptcha_keys()
      put_booking_toggle_var("RECAPTCHA_BOOKING_ENABLED")

      {:ok, lv, html} = live(conn, ~p"/admin/settings")

      assert html =~ "Default: Off, because a deprecated RECAPTCHA_*_ENABLED variable"
      assert has_element?(lv, ~s|#admin-setting-captcha_provider-none[aria-pressed="true"]|)
    end

    test "the default note follows the provider in the same page", %{conn: conn} do
      setup_config(:tymeslot, :captcha, [])
      without_config_baseline(:captcha_provider)
      delete_recaptcha_keys()
      note = "Default: ALTCHA, because no reCAPTCHA keys are set."

      {:ok, lv, html} = live(conn, ~p"/admin/settings")
      assert html =~ note

      lv |> element("#admin-setting-captcha_provider-recaptcha") |> render_click()
      refute render(lv) =~ note

      lv |> element("#admin-setting-captcha_provider-reset") |> render_click()
      assert render(lv) =~ note
    end

    test "the missing-keys warning follows the provider in the same page", %{conn: conn} do
      delete_recaptcha_keys()

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")
      refute has_element?(lv, "#setting-warning-captcha_provider")

      lv |> element("#admin-setting-captcha_provider-recaptcha") |> render_click()
      assert has_element?(lv, "#setting-warning-captcha_provider")

      lv |> element("#admin-setting-captcha_provider-altcha") |> render_click()
      refute has_element?(lv, "#setting-warning-captcha_provider")
    end

    test "a provider set in config names no default", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/admin/settings")

      refute html =~ "Default: ALTCHA"
      refute html =~ "Default: reCAPTCHA"
    end

    test "difficulty is muted unless the provider is ALTCHA", %{conn: conn} do
      setup_config(:tymeslot, :captcha, provider: "recaptcha")

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(lv, "[data-muted] h4", "ALTCHA difficulty")
      assert has_element?(lv, "#admin-setting-altcha_difficulty-high[disabled]")
      refute has_element?(lv, "[data-muted] h4", "Signup min score")
    end

    test "min scores are muted unless the provider is reCAPTCHA", %{conn: conn} do
      setup_config(:tymeslot, :captcha, provider: "altcha")

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(lv, "[data-muted] h4", "Signup min score")
      assert has_element?(lv, "[data-muted] h4", "Booking min score")
      assert has_element?(lv, "#setting-input-recaptcha_signup_min_score[disabled]")
      refute has_element?(lv, "[data-muted] h4", "ALTCHA difficulty")
    end

    test "the per-form toggles are live under ALTCHA", %{conn: conn} do
      {:ok, _settings} =
        AppSettings.update(%{captcha_provider: "altcha", captcha_booking_enabled: true})

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      refute has_element?(lv, "[data-muted] h4", "Bot protection on booking forms")
      refute has_element?(lv, ~s|button[phx-value-key="captcha_booking_enabled"][aria-disabled]|)
    end

    test "choosing the option already shown as the default stores it", %{conn: conn} do
      setup_config(:tymeslot, :captcha, [])
      without_config_baseline(:captcha_provider)
      delete_recaptcha_keys()

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")
      assert has_element?(lv, ~s|#admin-setting-captcha_provider-altcha[aria-pressed="true"]|)

      lv |> element("#admin-setting-captcha_provider-altcha") |> render_click()

      assert %{captcha_provider: "altcha"} = AppSettings.get!()
      assert has_element?(lv, "#admin-setting-captcha_provider-reset")
    end

    test "the per-form toggles are muted while the provider is off", %{conn: conn} do
      # Switched on, so only the provider can be what mutes it.
      {:ok, _settings} = AppSettings.update(%{captcha_booking_enabled: true})

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(lv, "[data-muted] h4", "Bot protection on booking forms")
    end

    test "reCAPTCHA without its keys warns on the provider row", %{conn: conn} do
      setup_config(:tymeslot, :captcha, provider: "recaptcha")
      delete_recaptcha_keys()

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(lv, "#setting-warning-captcha_provider", "RECAPTCHA_SECRET_KEY")
    end

    test "an invalid choice value is refused", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      render_click(lv, "set_choice", %{"key" => "captcha_provider", "choice" => "both"})

      assert has_element?(lv, "#setting-error-captcha_provider", "Choose one of the options")
      assert %{captcha_provider: nil} = AppSettings.get!()
      assert AppSettings.get(:captcha_provider) == "none"
    end

    test "a stored choice can be reset to its default", %{conn: conn} do
      {:ok, _settings} =
        AppSettings.update(%{captcha_provider: "altcha", altcha_difficulty: "high"})

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      assert has_element?(
               lv,
               ~s|#admin-setting-altcha_difficulty-reset[aria-label="Use the default for ALTCHA difficulty"]|
             )

      lv |> element("#admin-setting-altcha_difficulty-reset") |> render_click()

      assert %{altcha_difficulty: nil} = AppSettings.get!()
      refute has_element?(lv, "#admin-setting-altcha_difficulty-reset")
      # The button that had focus is gone, so focus moves to the chosen option.
      assert_push_event(lv, "ts:focus-chosen", %{id: "admin-setting-altcha_difficulty"})
    end

    test "a choice row at its default offers no reset", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/settings")

      refute has_element?(lv, "#admin-setting-altcha_difficulty-reset")
    end
  end

  # The booking page as far as the attendee form, where the bot check sits.
  defp booking_form_html(profile) do
    {:ok, view, _html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")
    BookingDriver.book(view, until: :attendee)
    render(view)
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
  # lockout guard, which considers any enabled SSO provider a valid fallback.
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
