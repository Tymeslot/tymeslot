defmodule Tymeslot.Auth.AdminBootstrapTest do
  # Not async: one test pins a setting, which lives in the global Application env.
  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag sync: [:app_env, :global_state]

  import Tymeslot.AppSettingsEnvHelpers, only: [pin_setting: 2, restore_app_settings_env: 1]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Test.AdminBootstrapHelpers, only: [reopen_admin_bootstrap: 1]

  alias ExUnit.CaptureLog
  alias Tymeslot.AppSettings.AppSettingsQueries
  alias Tymeslot.Auth.{AdminBootstrap, AdminUserQueries, UserQueries, UserSchema}

  import Tymeslot.Factory

  describe "maybe_promote_first_user/2" do
    setup :reopen_admin_bootstrap

    test "promotes the user when they are the only row in the table" do
      user = insert(:user)
      refute user.is_admin

      assert {:ok, promoted} = AdminBootstrap.maybe_promote_first_user(user)
      assert promoted.is_admin

      assert AdminUserQueries.count_admins() == 1
    end

    test "records that the install has been bootstrapped" do
      assert AppSettingsQueries.get_settings().admin_bootstrapped_at == nil

      {:ok, _promoted} = AdminBootstrap.maybe_promote_first_user(insert(:user))

      assert %DateTime{} = AppSettingsQueries.get_settings().admin_bootstrapped_at
    end

    # The gate is a one-way latch, not "is this the only row right now": an
    # install whose sole user deleted their account must not hand admin to
    # whoever signs up next.
    test "does NOT promote a lone user once the install has been bootstrapped" do
      first = insert(:user)
      {:ok, %{is_admin: true} = first} = AdminBootstrap.maybe_promote_first_user(first)
      {:ok, _deleted} = UserQueries.delete_user_row(first)

      stranger = insert(:user)

      assert {:ok, returned} = AdminBootstrap.maybe_promote_first_user(stranger)
      refute returned.is_admin
      refute AdminUserQueries.any_admin?()
    end

    test "does NOT promote when other users already exist" do
      _existing = insert(:user)
      newcomer = insert(:user)

      assert {:ok, returned} = AdminBootstrap.maybe_promote_first_user(newcomer)
      refute returned.is_admin

      assert AdminUserQueries.count_admins() == 0
    end

    test "does NOT promote when other users exist even if no admin exists" do
      # This is the upgrade-from-existing-install scenario: the table has
      # users (carried over from before the is_admin column existed) but no
      # admin yet. A random new signup must NOT be able to claim admin.
      _existing_one = insert(:user)
      _existing_two = insert(:user)
      newcomer = insert(:user)

      refute AdminUserQueries.any_admin?()

      assert {:ok, returned} = AdminBootstrap.maybe_promote_first_user(newcomer)
      refute returned.is_admin
      refute AdminUserQueries.any_admin?()
    end
  end

  describe "warn_if_orphaned_install/0" do
    test "logs a warning when users exist but no admin" do
      insert(:user)

      log =
        CaptureLog.capture_log(fn ->
          assert :ok = AdminBootstrap.warn_if_orphaned_install()
        end)

      assert log =~ ~r/no admin/i
    end

    test "logs nothing about an install whose admin UI is switched off" do
      with_scoped_config(:tymeslot, :enable_admin_ui, false)
      insert(:user)

      log =
        CaptureLog.capture_log(fn ->
          assert :ok = AdminBootstrap.warn_if_orphaned_install()
        end)

      refute log =~ ~r/no admin/i
    end

    test "returns :ok silently when users and admins both exist" do
      insert(:user, is_admin: true)

      log =
        CaptureLog.capture_log(fn ->
          assert :ok = AdminBootstrap.warn_if_orphaned_install()
        end)

      refute log =~ ~r/no admin/i
    end

    test "returns :ok silently on a fresh install with no users" do
      reopen_admin_bootstrap(%{})

      log =
        CaptureLog.capture_log(fn ->
          assert :ok = AdminBootstrap.warn_if_orphaned_install()
        end)

      refute log =~ ~r/no admin|no accounts/i
    end

    test "warns, with the way back in, when every account of a bootstrapped install is gone" do
      reopen_admin_bootstrap(%{})
      AppSettingsQueries.claim_admin_bootstrap()

      log =
        CaptureLog.capture_log(fn ->
          assert :ok = AdminBootstrap.warn_if_orphaned_install()
        end)

      assert log =~ ~r/no accounts/i
      assert log =~ "Tymeslot.Release.reopen_registration()"
    end

    test "names the variable instead when REGISTRATION_ENABLED fixes registration" do
      restore_app_settings_env(%{})
      reopen_admin_bootstrap(%{})
      AppSettingsQueries.claim_admin_bootstrap()
      pin_setting(:registration_enabled, "REGISTRATION_ENABLED")

      log =
        CaptureLog.capture_log(fn ->
          assert :ok = AdminBootstrap.warn_if_orphaned_install()
        end)

      assert log =~ "REGISTRATION_ENABLED=true"
      refute log =~ "reopen_registration"
    end
  end

  describe "is_admin field guarantees" do
    test "no public UserSchema changeset accepts :is_admin from params" do
      attrs = %{
        "email" => "attacker@example.com",
        "password" => "ValidPass123!",
        "password_confirmation" => "ValidPass123!",
        "name" => "Attacker",
        "is_admin" => true
      }

      changeset = UserSchema.registration_changeset(%UserSchema{}, attrs)

      refute Map.has_key?(changeset.changes, :is_admin)
    end

    test "admin_changeset/2 is the only path to set is_admin" do
      user = insert(:user)

      changeset = UserSchema.admin_changeset(user, true)

      assert Map.fetch(changeset.changes, :is_admin) == {:ok, true}
    end
  end
end
