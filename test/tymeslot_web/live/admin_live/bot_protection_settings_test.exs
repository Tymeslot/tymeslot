defmodule TymeslotWeb.AdminLive.BotProtectionSettingsTest do
  @moduledoc """
  The admin settings page's bot-protection rows: the provider, its computed
  default and why, the ALTCHA difficulty, and their effect on the booking
  form.
  """

  use TymeslotWeb.ConnCase, async: false

  @moduletag :live
  @moduletag :auth
  @moduletag :security
  @moduletag sync: [:app_env, :global_state, :system_env]

  import Phoenix.LiveViewTest
  import Tymeslot.Factory
  import Tymeslot.AppSettingsEnvHelpers, only: [without_config_baseline: 1]
  import Tymeslot.AuthTestHelpers
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.ConfigTestHelpers, only: [setup_config: 3]
  import Tymeslot.Test.RecaptchaKeys, only: [delete_recaptcha_keys: 0, put_booking_toggle_var: 1]

  alias Tymeslot.AppSettings
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias TymeslotWeb.BookingDriver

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

    # The widget runs only on pages browsers treat as a secure context, so an
    # instance served over plain HTTP refuses every form ALTCHA protects.
    test "ALTCHA on a plain-HTTP public address warns on the provider row", %{conn: conn} do
      serve_from("http://book.example.com")

      {:ok, lv, _html} = live(conn, ~p"/admin/settings")
      refute has_element?(lv, "#setting-warning-captcha_provider")

      lv |> element("#admin-setting-captcha_provider-altcha") |> render_click()
      assert has_element?(lv, "#setting-warning-captcha_provider", "URL_SCHEME=https")
    end

    test "ALTCHA on an HTTPS or local public address shows no warning", %{conn: conn} do
      setup_config(:tymeslot, :captcha, provider: "altcha")

      for url <- ["https://book.example.com", "http://localhost:4000"] do
        serve_from(url)

        {:ok, lv, _html} = live(conn, ~p"/admin/settings")
        refute has_element?(lv, "#setting-warning-captcha_provider"), url
      end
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

  # `Endpoint.url/0` reads the URL the endpoint warmed up into
  # `:persistent_term`: swapping it changes the public address every caller
  # sees until the test exits.
  defp serve_from(url) do
    key = {Phoenix.Endpoint, TymeslotWeb.Endpoint}
    original = :persistent_term.get(key)
    :persistent_term.put(key, %{original | url: url, struct_url: URI.parse(url)})
    on_exit(fn -> :persistent_term.put(key, original) end)
  end

  # The booking page as far as the attendee form, where the bot check sits.
  defp booking_form_html(profile) do
    {:ok, view, _html} = live(build_conn(), "/#{profile.username}?timezone=Etc/UTC")
    BookingDriver.book(view, until: :attendee)
    render(view)
  end
end
