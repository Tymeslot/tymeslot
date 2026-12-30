defmodule Tymeslot.Auth.AdminUserQueriesTest do
  @moduledoc false

  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :queries

  alias Tymeslot.Auth.AdminUserQueries

  # Backs the lockout guard in `Tymeslot.AppSettings.LockoutPolicy`: it must
  # count only admins the sign-in itself would admit, or the guard can be
  # talked into disabling the last working sign-in path.
  describe "any_admin_can_sign_in?/2 with a password" do
    test "true for an admin with a verified, non-OAuth password account" do
      insert(:user, is_admin: true)

      assert AdminUserQueries.any_admin_can_sign_in?([:password])
      refute AdminUserQueries.any_admin_can_sign_in?([:google, :github, :oauth])
      refute AdminUserQueries.any_admin_can_sign_in?([])
    end

    test "false for an unverified admin, even with a password hash set" do
      insert(:unverified_user, is_admin: true)

      refute AdminUserQueries.any_admin_can_sign_in?([:password])
    end

    test "false for an OAuth-only admin, even with a leftover password hash" do
      insert(:user, is_admin: true, provider: "google", google_user_id: "google-1")

      refute AdminUserQueries.any_admin_can_sign_in?([:password])
    end

    test "false when no admin has a password hash at all" do
      insert(:user, is_admin: true, password_hash: nil)
      insert(:user, is_admin: false)

      refute AdminUserQueries.any_admin_can_sign_in?([:password])
    end
  end

  describe "any_admin_can_sign_in?/2 with a provider" do
    test "counts only the provider the admin's identity is at" do
      insert(:sso_user, is_admin: true)

      assert AdminUserQueries.any_admin_can_sign_in?([:oauth])
      refute AdminUserQueries.any_admin_can_sign_in?([:password, :google, :github])
    end

    test "false when the identity belongs to someone who is not an admin" do
      insert(:sso_user, is_admin: false)

      refute AdminUserQueries.any_admin_can_sign_in?([:oauth])
    end

    test "false for an admin whose account is about to be deleted" do
      insert(:sso_user, is_admin: true, deletion_scheduled_at: DateTime.utc_now(:second))

      refute AdminUserQueries.any_admin_can_sign_in?([:oauth])
    end

    for {path, identity} <- [
          google: [provider: "google", google_user_id: "google-unverified"],
          github: [provider: "github", github_user_id: "github-unverified"],
          oauth: [provider: "oauth", provider_uid: "oidc-unverified"]
        ] do
      test "an unverified admin with a #{path} identity might sign in, but does not count" do
        insert(
          :user,
          [is_admin: true, verified_at: nil, password_hash: nil] ++ unquote(identity)
        )

        refute AdminUserQueries.any_admin_can_sign_in?([unquote(path)])
        assert AdminUserQueries.count_signin_capable_admins_excluding(0, [unquote(path)]) == 0

        assert AdminUserQueries.any_admin_might_sign_in?([unquote(path)])
        refute AdminUserQueries.any_admin_might_sign_in?([:password])
      end
    end
  end

  describe "any_admin_might_sign_in?/2" do
    test "true for a verified password admin, false for an unverified one" do
      insert(:unverified_user, is_admin: true)
      refute AdminUserQueries.any_admin_might_sign_in?([:password, :oauth])

      insert(:user, is_admin: true)
      assert AdminUserQueries.any_admin_might_sign_in?([:password])
    end
  end

  describe "lock_admins/0" do
    # Two lockers taking the same rows in different orders can deadlock; in id
    # order they queue instead.
    test "locks every admin, in id order" do
      ids = for _i <- 1..3, do: insert(:user, is_admin: true).id
      _not_admin = insert(:user)

      handler = "lock-admins-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler,
        [:tymeslot, :repo, :query],
        fn _event, _m, meta, _c ->
          # Only this test's own query: the handler is global, the test async.
          if self() == parent and meta[:query] =~ "FOR UPDATE",
            do: send(parent, {:locking_query, meta[:query]})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, locked} = Repo.transaction(fn -> AdminUserQueries.lock_admins() end)

      assert Enum.map(locked, & &1.id) == Enum.sort(ids)
      assert_received {:locking_query, query}
      assert query =~ ~r/ORDER BY .*"id".* FOR UPDATE/
    end
  end
end
