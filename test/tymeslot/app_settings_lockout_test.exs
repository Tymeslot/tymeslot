defmodule Tymeslot.AppSettingsLockoutTest do
  @moduledoc """
  Lockout-protection tests for `Tymeslot.AppSettings.update/1`: the guard that
  refuses any settings change which would leave no usable authentication path
  for the admins who can currently sign in. Split out of `AppSettingsTest` to
  keep each module focused and under the large-module line cap.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :infrastructure
  @moduletag sync: :app_env

  import ExUnit.CaptureLog
  import Tymeslot.Factory
  import Tymeslot.AppSettingsEnvHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AppSettings
  alias Tymeslot.AppSettings.LockoutPolicy

  setup :restore_app_settings_env

  # Enables the generic OIDC provider WITHOUT any client credentials — the
  # brick scenario: a login button that cannot complete a sign-in.
  defp enable_credentialless_oauth do
    original = Application.get_env(:tymeslot, :oauth_provider)

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:tymeslot, :oauth_provider)
        value -> Application.put_env(:tymeslot, :oauth_provider, value)
      end
    end)

    Application.put_env(:tymeslot, :oauth_provider, client_id: nil, client_secret: nil)

    Application.put_env(:tymeslot, :social_auth,
      google_enabled: false,
      github_enabled: false,
      oauth_enabled: true
    )
  end

  # Lockout protection: disabling password auth while at least one admin
  # signs in with email + password would lock that admin out of their own
  # account — having OAuth configured globally does not help if their
  # personal account has no OAuth identity linked. update/1 must refuse the
  # change in that situation.
  describe "lockout protection" do
    test "refuses to disable password_auth_enabled while a password-auth admin exists" do
      # Default factory user has a password_hash → counts as using password auth.
      # Force SSO off so the guard sees no alternative auth path.
      clamp_sso_disabled()
      insert(:user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{password_auth_enabled: false})

      # And the side effect did not happen — runtime value is still true.
      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
    end

    test "allows disabling password_auth_enabled when no admin uses password auth" do
      # OAuth-only admin: password auth is not their sign-in path, so disabling
      # it does not lock them out.
      insert(:user, is_admin: true, password_hash: nil, google_user_id: "google-123")

      # Non-admin password users do not block the toggle.
      insert(:user, is_admin: false)

      assert {:ok, _settings} = AppSettings.update(%{password_auth_enabled: false})
      assert Application.get_env(:tymeslot, :password_auth_enabled) == false
    end

    test "allows disabling password_auth_enabled when the only password admin is unverified" do
      # An unverified admin has a password_hash on file but cannot pass
      # Authentication.verify_user_password/2's gate, so they are not a
      # usable password-auth path and must not block the toggle.
      clamp_sso_disabled()
      insert(:user, is_admin: true, verified_at: nil)

      assert {:ok, _settings} = AppSettings.update(%{password_auth_enabled: false})
      assert Application.get_env(:tymeslot, :password_auth_enabled) == false
    end

    test "allows disabling password_auth_enabled when the only password admin is OAuth-only" do
      # provider != "email"/nil means the login gate rejects password sign-in
      # outright, regardless of the leftover password_hash.
      clamp_sso_disabled()
      insert(:user, is_admin: true, provider: "google", google_user_id: "google-456")

      assert {:ok, _settings} = AppSettings.update(%{password_auth_enabled: false})
      assert Application.get_env(:tymeslot, :password_auth_enabled) == false
    end

    test "allows updates to unrelated settings even with a password-auth admin" do
      insert(:user, is_admin: true)

      assert {:ok, _settings} = AppSettings.update(%{registration_enabled: false})
    end

    test "allows re-enabling password_auth_enabled from an already locked-out state" do
      # Force the system into a locked-out state without going through update/1
      # (mirrors what could happen if env vars + DB were misconfigured at boot).
      Application.put_env(:tymeslot, :password_auth_enabled, false)

      # Admin recovers via a still-valid session — re-enabling must succeed
      # even though a password-auth admin exists (re-enabling can't lock anyone
      # out; it restores their sign-in path).
      insert(:user, is_admin: true)

      assert {:ok, _settings} = AppSettings.update(%{password_auth_enabled: true})
      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
    end
  end

  # SSO must only count as a usable auth path when the provider is enabled AND
  # has client credentials configured. Otherwise an admin could enable a
  # credential-less provider (a dead login button), disable password auth, and
  # brick the install with no working sign-in path.
  describe "lockout protection — SSO credential awareness" do
    test "refuses to disable password auth when the only SSO provider has no credentials" do
      # The brick scenario: OIDC toggled on, but OAUTH_CLIENT_ID/SECRET unset.
      enable_credentialless_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{password_auth_enabled: false})

      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
    end

    # Sign-in with a provider never matches an account by email, so a provider
    # is a way in only for an admin whose account carries an identity there.
    test "refuses to disable password auth when no admin has an identity at the enabled provider" do
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)
      insert(:sso_user, is_admin: false)

      assert AppSettings.effective_values()[:password_auth_enabled].locked_states == [false]

      assert {:error, :would_lock_out} =
               AppSettings.update(%{password_auth_enabled: false})

      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
    end

    test "refuses to disable password auth when an admin's identity is at a switched-off provider" do
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true, google_user_id: "google-321")

      assert {:error, :would_lock_out} =
               AppSettings.update(%{password_auth_enabled: false})
    end

    test "allows disabling password auth when one of several admins has an identity at the provider" do
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)
      insert(:sso_user, is_admin: true)

      assert AppSettings.effective_values()[:password_auth_enabled].locked_states == []
      assert {:ok, _settings} = AppSettings.update(%{password_auth_enabled: false})
      assert Application.get_env(:tymeslot, :password_auth_enabled) == false
    end

    test "refuses to disable password auth when the only admin with an identity is being deleted" do
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)
      insert(:sso_user, is_admin: true, deletion_scheduled_at: DateTime.utc_now(:second))

      assert {:error, :would_lock_out} =
               AppSettings.update(%{password_auth_enabled: false})
    end

    test "refuses to disable the only provider an admin signs in with while another is still on" do
      enable_credentialed_oauth()

      with_scoped_system_env(%{
        "GOOGLE_CLIENT_ID" => "google-id",
        "GOOGLE_CLIENT_SECRET" => "google-secret"
      })

      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:sso_user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{google_auth_enabled: true, oauth_auth_enabled: false})
    end

    test "refuses to disable the last credentialed SSO provider while password auth is unusable" do
      # Password auth is off, so the credentialed OIDC provider is the only
      # working path. Turning it off would lock everyone out.
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      insert(:sso_user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{oauth_auth_enabled: false})

      social_auth = Application.get_env(:tymeslot, :social_auth, [])
      assert Keyword.get(social_auth, :oauth_enabled) == true
    end

    test "locked_states flags oauth_auth_enabled -> false when it is the only usable path" do
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      insert(:sso_user, is_admin: true)

      values = AppSettings.effective_values()

      assert values[:oauth_auth_enabled].locked_states == [false]
    end

    test "locked_states is empty for oauth_auth_enabled when password auth is also usable" do
      enable_credentialed_oauth()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)

      values = AppSettings.effective_values()

      assert values[:oauth_auth_enabled].locked_states == []
    end

    test "refuses to switch to an OIDC provider that has credentials but no endpoints" do
      enable_credentialed_oauth()
      config = Application.get_env(:tymeslot, :oauth_provider)
      Application.put_env(:tymeslot, :oauth_provider, Keyword.put(config, :token_url, " "))
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{
                 password_auth_enabled: false,
                 google_auth_enabled: false,
                 github_auth_enabled: false,
                 oauth_auth_enabled: true
               })

      assert LockoutPolicy.usable_signin_paths() == [:password]
    end

    test "usable_signin_paths lists only SSO providers that are enabled and configured" do
      Application.put_env(:tymeslot, :password_auth_enabled, false)

      enable_credentialless_oauth()
      assert LockoutPolicy.usable_signin_paths() == []

      enable_credentialed_oauth()
      assert LockoutPolicy.usable_signin_paths() == [:oauth]

      clamp_sso_disabled()
      assert LockoutPolicy.usable_signin_paths() == []
    end

    test "usable_signin_paths lists password only while password sign-in is on" do
      clamp_sso_disabled()

      Application.put_env(:tymeslot, :password_auth_enabled, true)
      assert LockoutPolicy.usable_signin_paths() == [:password]

      Application.put_env(:tymeslot, :password_auth_enabled, false)
      assert LockoutPolicy.usable_signin_paths() == []
    end
  end

  # The lockout guard must run against the row-locked DB state inside the
  # update transaction, not against pre-transaction Application env, and it
  # must not be bypassable via string keys or evaded by a multi-key update.
  # Signing in at a provider that vouches for the email verifies the account, so
  # the provider may be an unverified admin's way in, but it is not a certain one.
  describe "lockout protection — an unverified admin with an SSO identity" do
    setup do
      enable_credentialed_oauth()
      insert(:sso_user, is_admin: true, verified_at: nil)
      :ok
    end

    test "refuses to disable password auth when the only other admin needs it" do
      insert(:user, is_admin: true)

      assert {:error, :would_lock_out} = AppSettings.update(%{password_auth_enabled: false})
    end

    test "refuses to disable the provider when it is the only possible way in" do
      assert {:error, :would_lock_out} = AppSettings.update(%{oauth_auth_enabled: false})
    end

    test "allows other changes when no admin is sure to be able to sign in" do
      assert {:ok, _settings} =
               AppSettings.update(%{password_auth_enabled: false, registration_enabled: false})
    end
  end

  describe "lockout protection — guard integrity" do
    test "a multi-key update disabling every auth path at once is rejected atomically" do
      # Password auth on (and an admin uses it); Google "on" but no creds.
      clamp_sso_disabled()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{
                 password_auth_enabled: false,
                 google_auth_enabled: false
               })

      # Nothing was committed — password auth is still on and the row has no
      # override persisted for it.
      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
      assert AppSettings.get!().password_auth_enabled == nil
    end

    test "string-keyed update cannot bypass the lockout guard" do
      clamp_sso_disabled()
      Application.put_env(:tymeslot, :password_auth_enabled, true)
      insert(:user, is_admin: true)

      assert {:error, :would_lock_out} =
               AppSettings.update(%{"password_auth_enabled" => false})

      assert Application.get_env(:tymeslot, :password_auth_enabled) == true
    end

    test "string-keyed update applies normally when it does not cause lockout" do
      assert {:ok, _settings} = AppSettings.update(%{"registration_enabled" => false})
      assert Application.get_env(:tymeslot, :registration_enabled) == false
    end

    test "an unrecognised key is rejected with a changeset rather than silently applied" do
      assert {:error, %Ecto.Changeset{} = changeset} =
               AppSettings.update(%{"not_a_real_setting" => true})

      assert changeset.errors != []
    end

    test "guard runs against the merged DB row, not pre-update Application env" do
      # DB already has password auth disabled (committed override), but the
      # live Application env still reads true. A second update toggling the
      # last SSO provider off must be evaluated against the DB row (password
      # off) and therefore be rejected — proving the guard reads merged state.
      enable_credentialed_oauth()
      insert(:user, is_admin: true)
      insert(:sso_user, is_admin: true)

      # Establish credentialed OIDC as the ONLY usable SSO path, persisted as DB
      # overrides. Env-only settings don't survive here: each update's
      # flush_overrides restores every non-overridden key to its boot baseline,
      # and the test environment boots with Google/GitHub credentialed and
      # enabled — so without persisting them OFF, they remain usable paths and
      # disabling OAuth would (correctly) not lock anyone out.
      {:ok, _sso} =
        AppSettings.update(%{
          google_auth_enabled: false,
          github_auth_enabled: false,
          oauth_auth_enabled: true
        })

      {:ok, _settings} = AppSettings.update(%{password_auth_enabled: false})

      assert {:error, :would_lock_out} =
               AppSettings.update(%{oauth_auth_enabled: false})
    end
  end

  # `locked_states_for(:meeting_payments_enabled, ...)` greys the toggle out
  # in the UI when no Stripe platform key is configured, but that is only a
  # hint: the actual enforcement has to live on the write path, or a
  # race-conditioned or scripted request could enable payments with no way
  # to complete Stripe Connect onboarding.
  describe "lockout protection — meeting payments write-path guard" do
    test "refuses to enable meeting_payments_enabled with no Stripe platform key configured" do
      Application.put_env(:tymeslot, :stripe_secret_key, "sk_test_fake")

      assert {:error, :would_lock_out} =
               AppSettings.update(%{meeting_payments_enabled: true})

      assert Application.get_env(:tymeslot, :meeting_payments_enabled) in [false, nil]
    end

    test "allows enabling meeting_payments_enabled once a Stripe platform key is configured" do
      Application.put_env(:tymeslot, :stripe_secret_key, "sk_test_51Hxxxxxxxxxxxxxxxxxxxxxx")

      on_exit(fn ->
        Application.put_env(:tymeslot, :stripe_secret_key, "sk_test_fake")
      end)

      assert {:ok, _settings} = AppSettings.update(%{meeting_payments_enabled: true})
      assert Application.get_env(:tymeslot, :meeting_payments_enabled) == true
    end

    test "an unrelated update still succeeds when payments are already enabled without a Stripe key" do
      # Mirrors an install where meeting payments are on at the config layer
      # (or via a prior DB override) with no Stripe platform credentials —
      # the guard must only refuse a write that itself turns payments on, not
      # every subsequent update to unrelated settings.
      Application.put_env(:tymeslot, :meeting_payments_enabled, true)
      Application.put_env(:tymeslot, :stripe_secret_key, "sk_test_fake")

      assert {:ok, _settings} = AppSettings.update(%{email_brand_name: "X"})
    end

    test "locked_states for password_auth_enabled is unaffected by an unconfigured payments toggle" do
      Application.put_env(:tymeslot, :meeting_payments_enabled, true)
      Application.put_env(:tymeslot, :stripe_secret_key, "sk_test_fake")
      insert(:user, is_admin: true, password_hash: nil, google_user_id: "google-789")

      values = AppSettings.effective_values()

      assert values[:password_auth_enabled].locked_states == []
    end
  end

  describe "settings fixed by an environment variable" do
    test "a pinned PASSWORD_AUTH_ENABLED=false outranks a stored true in the guard" do
      enable_credentialed_oauth()
      insert(:user, is_admin: true)
      insert(:sso_user, is_admin: true)

      {:ok, _settings} =
        AppSettings.update(%{password_auth_enabled: true, oauth_auth_enabled: true})

      # The operator then sets PASSWORD_AUTH_ENABLED=false and restarts.
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      pin_setting(:password_auth_enabled, "PASSWORD_AUTH_ENABLED")
      AppSettings.load!()

      # SSO is now the only way in, so switching it off must be refused.
      assert {:error, :would_lock_out} = AppSettings.update(%{oauth_auth_enabled: false})
      assert AppSettings.effective_values()[:oauth_auth_enabled].locked_states == [false]
    end
  end

  # The boot-time check: an operator's variables, unlike the admin page, are
  # not stopped by the guard, so a pin can leave every admin locked out.
  # The upgrade scenario: password sign-in switched off and OIDC on from the
  # admin page, then ENABLE_OAUTH_AUTH=false set and the app restarted.
  defp boot_with_oauth_pinned_off do
    enable_credentialed_oauth()
    insert(:sso_user, is_admin: true)

    {:ok, _settings} =
      AppSettings.update(%{password_auth_enabled: false, oauth_auth_enabled: true})

    Application.put_env(:tymeslot, :social_auth,
      google_enabled: false,
      github_enabled: false,
      oauth_enabled: false
    )

    pin_setting(:oauth_auth_enabled, "ENABLE_OAUTH_AUTH")
    AppSettings.load!()
  end

  describe "pins_blocking_sign_in/0 and warn_if_pins_block_sign_in/0" do
    test "names the pin when it leaves no sign-in path" do
      boot_with_oauth_pinned_off()

      assert LockoutPolicy.pins_blocking_sign_in() == [{:oauth_auth_enabled, "ENABLE_OAUTH_AUTH"}]
    end

    test "logs an error naming the variable and how to recover" do
      boot_with_oauth_pinned_off()

      log = capture_log([level: :error], fn -> AppSettings.warn_if_pins_block_sign_in() end)

      assert log =~ "No admin can sign in"
      assert log =~ "ENABLE_OAUTH_AUTH"
      assert log =~ "then restart"
    end

    test "names a pinned-on provider that has no credentials" do
      enable_credentialless_oauth()
      insert(:user, is_admin: true)
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      pin_setting(:oauth_auth_enabled, "ENABLE_OAUTH_AUTH")

      assert LockoutPolicy.pins_blocking_sign_in() == [{:oauth_auth_enabled, "ENABLE_OAUTH_AUTH"}]
    end

    test "names PASSWORD_AUTH_ENABLED=false when no admin has an identity at the enabled provider" do
      enable_credentialed_oauth()
      insert(:user, is_admin: true)
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      pin_setting(:password_auth_enabled, "PASSWORD_AUTH_ENABLED")

      assert LockoutPolicy.pins_blocking_sign_in() ==
               [{:password_auth_enabled, "PASSWORD_AUTH_ENABLED"}]
    end

    test "is empty when a pin leaves another path usable" do
      clamp_sso_disabled()
      insert(:user, is_admin: true)
      pin_setting(:oauth_auth_enabled, "ENABLE_OAUTH_AUTH")

      assert LockoutPolicy.pins_blocking_sign_in() == []
    end

    test "is empty when the enabled provider might let an unverified admin in" do
      enable_credentialed_oauth()
      insert(:sso_user, is_admin: true, verified_at: nil)
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      pin_setting(:password_auth_enabled, "PASSWORD_AUTH_ENABLED")

      assert LockoutPolicy.pins_blocking_sign_in() == []
    end

    test "stays quiet about a lockout no pin is involved in" do
      clamp_sso_disabled()
      insert(:user, is_admin: true)
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      pin_setting(:registration_enabled, "REGISTRATION_ENABLED")

      assert LockoutPolicy.pins_blocking_sign_in() == []

      log = capture_log([level: :error], fn -> AppSettings.warn_if_pins_block_sign_in() end)
      refute log =~ "No admin can sign in"
    end

    test "is empty when no admin exists" do
      clamp_sso_disabled()
      Application.put_env(:tymeslot, :password_auth_enabled, false)
      pin_setting(:oauth_auth_enabled, "ENABLE_OAUTH_AUTH")

      assert LockoutPolicy.pins_blocking_sign_in() == []
    end
  end
end
