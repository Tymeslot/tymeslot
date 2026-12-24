defmodule Tymeslot.Auth.TelemetryTest do
  @moduledoc """
  The accounts events, driven through the context functions that emit them:
  sign-ups, sign-ins and their failures, password and email changes, and the
  admin's user management. Account deletion has its own file beside the
  deletion modules.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag :integration

  import Tymeslot.AuthTestHelpers, only: [isolated_request_opts: 0]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory

  alias Tymeslot.Auth
  alias Tymeslot.Auth.{AccountTokens, AdminRoles, Authentication, Invitations, PasswordReset}
  alias Tymeslot.Auth.OAuth.UserRegistration
  alias Tymeslot.Auth.{Registration, UserTokenQueries}
  alias Tymeslot.Security.{Password, RateLimiter, Token}
  alias Tymeslot.Test.{JobRefusal, TelemetryCapture}

  @password "Password123!"
  @signed_up [:tymeslot, :auth, :signed_up]
  @login_failed [:tymeslot, :auth, :login_failed]
  @admin_action [:tymeslot, :admin, :action]

  defp unique_opts, do: isolated_request_opts()

  defp registration_params do
    n = System.unique_integer([:positive])

    %{
      "email" => "telemetry-#{n}@example.com",
      "password" => "ValidPassword123!",
      "password_confirmation" => "ValidPassword123!",
      "name" => "Telemetry",
      "terms_accepted" => "true"
    }
  end

  describe "signed_up" do
    test "a password registration is counted as a password sign-up with no provider" do
      ref = TelemetryCapture.attach([@signed_up])
      :ok = Auth.subscribe_to_user_registrations()

      assert {:ok, user, _conn} = Registration.register_user(registration_params(), unique_opts())

      assert_received {@signed_up, ^ref, %{count: 1}, %{method: :password, provider: :none}}
      user_id = user.id
      assert_received {:user_registered, %{user_id: ^user_id, method: :password}}
    end

    test "a social sign-up carries its provider" do
      ref = TelemetryCapture.attach([@signed_up])
      :ok = Auth.subscribe_to_user_registrations()
      uid = "gh-#{System.unique_integer([:positive])}"

      assert {:ok, user} =
               UserRegistration.create_oauth_user(
                 :github,
                 %{provider_uid: uid, email: "#{uid}@example.com"},
                 %{}
               )

      assert_received {@signed_up, ^ref, %{count: 1}, %{method: :oauth, provider: :github}}
      user_id = user.id
      assert_received {:user_registered, %{user_id: ^user_id, method: :oauth}}
    end

    test "an invited account is counted as an invitation sign-up" do
      with_scoped_config(:tymeslot, :enable_admin_ui, true)
      admin = insert(:user, is_admin: true)
      ref = TelemetryCapture.attach([@signed_up])
      :ok = Auth.subscribe_to_user_registrations()

      assert {:ok, user} =
               Invitations.invite(
                 admin,
                 "invited-#{System.unique_integer([:positive])}@example.com"
               )

      assert_received {@signed_up, ^ref, %{count: 1}, %{method: :invitation, provider: :none}}
      user_id = user.id
      assert_received {:user_registered, %{user_id: ^user_id, method: :invitation}}
    end

    test "a refused registration counts nothing" do
      ref = TelemetryCapture.attach([@signed_up])
      params = Map.put(registration_params(), "password", "short")

      assert {:error, :input, _changeset} = Registration.register_user(params, unique_opts())

      refute_received {@signed_up, ^ref, _measurements, _metadata}
    end
  end

  describe "login_completed and login_failed" do
    setup do
      {:ok, ip: unique_opts()[:ip]}
    end

    test "a password sign-in is counted with no provider", %{ip: ip} do
      user = insert(:user)
      ref = TelemetryCapture.attach([[:tymeslot, :auth, :login_completed], @login_failed])

      assert {:ok, _user, _message} =
               Authentication.authenticate_user(user.email, @password, ip: ip)

      assert_received {[:tymeslot, :auth, :login_completed], ^ref, %{count: 1},
                       %{method: :password, provider: :none}}

      refute_received {@login_failed, ^ref, _measurements, _metadata}
    end

    test "an unknown address, a wrong password, a social account and an unverified account each have a reason",
         %{ip: ip} do
      ref = TelemetryCapture.attach([@login_failed, [:tymeslot, :auth, :login_completed]])
      hash = Password.hash_password(@password)
      social = insert(:user, provider: "github", password_hash: hash)
      unverified = insert(:unverified_user, password_hash: hash)
      known = insert(:user)

      Authentication.authenticate_user("nobody-#{known.id}@example.com", @password, ip: ip)
      assert_received {@login_failed, ^ref, %{count: 1}, %{reason: :user_not_found}}

      Authentication.authenticate_user(known.email, "WrongPass123!", ip: ip)
      assert_received {@login_failed, ^ref, %{count: 1}, %{reason: :invalid_password}}

      Authentication.authenticate_user(social.email, @password, ip: ip)
      assert_received {@login_failed, ^ref, %{count: 1}, %{reason: :oauth_user}}

      Authentication.authenticate_user(unverified.email, @password, ip: ip)
      assert_received {@login_failed, ^ref, %{count: 1}, %{reason: :email_not_verified}}

      refute_received {[:tymeslot, :auth, :login_completed], ^ref, _measurements, _metadata}
    end

    test "the failure that crosses the throttle is a lockout", %{ip: ip} do
      user = insert(:user)
      ref = TelemetryCapture.attach([[:tymeslot, :auth, :lockout]])

      # Nine failures leave the pair one short of the threshold.
      for _attempt <- 1..9, do: RateLimiter.record_auth_attempt(user.email, ip, false)
      refute_received {[:tymeslot, :auth, :lockout], ^ref, _measurements, _metadata}

      assert {:error, :invalid_password, _message} =
               Authentication.authenticate_user(user.email, "WrongPass123!", ip: ip)

      assert_received {[:tymeslot, :auth, :lockout], ^ref, %{count: 1}, metadata}
      assert metadata == %{}
    end
  end

  describe "password_reset" do
    @password_reset [:tymeslot, :auth, :password_reset]

    test "a request, an unusable link and a completed reset are told apart" do
      user = insert(:user)
      ref = TelemetryCapture.attach([@password_reset])
      opts = unique_opts()

      assert {:ok, :reset_initiated, _message} = PasswordReset.initiate_reset(user.email, opts)
      assert_received {@password_reset, ^ref, %{count: 1}, %{stage: :requested}}

      assert {:error, :invalid_token, _message} =
               PasswordReset.reset_password("not-a-token", "NewPass456!", "NewPass456!", opts)

      assert_received {@password_reset, ^ref, %{count: 1}, %{stage: :token_invalid}}

      {:ok, _user, token} = AccountTokens.issue(:reset, user)
      assert {:ok, _user, _message} = PasswordReset.verify_token(token)
      refute_received {@password_reset, ^ref, _measurements, %{stage: :token_invalid}}

      assert {:ok, _user, _message} =
               PasswordReset.reset_password(token, "NewPass456!", "NewPass456!", opts)

      assert_received {@password_reset, ^ref, %{count: 1}, %{stage: :completed}}
    end

    test "checking a link counts nothing, however often the page re-checks it" do
      user = insert(:user)
      {:ok, _user, token} = AccountTokens.issue(:reset, user)
      ref = TelemetryCapture.attach([@password_reset])

      for _render <- 1..3 do
        assert {:error, :invalid_token, _message} = PasswordReset.verify_token("not-a-token")
        assert {:ok, _user, _message} = PasswordReset.verify_token(token)
      end

      refute_received {@password_reset, ^ref, _measurements, _metadata}
    end

    test "a rejected new password completes nothing and is not an invalid link" do
      user = insert(:user)
      {:ok, _user, token} = AccountTokens.issue(:reset, user)
      ref = TelemetryCapture.attach([@password_reset])

      assert {:error, :invalid_input, _message} =
               PasswordReset.reset_password(token, "short", "short", unique_opts())

      refute_received {@password_reset, ^ref, _measurements, _metadata}
    end

    test "a request that fails validation is not counted" do
      ref = TelemetryCapture.attach([@password_reset])

      assert {:error, :invalid_input, _message} = PasswordReset.initiate_reset("", unique_opts())

      refute_received {@password_reset, ^ref, _measurements, _metadata}
    end
  end

  describe "password_changed" do
    @password_changed [:tymeslot, :auth, :password_changed]

    test "is counted once the password has changed, and not for a wrong current password" do
      user = insert(:user, password_hash: Password.hash_password("CurrentPass123!"))
      ref = TelemetryCapture.attach([@password_changed])
      opts = unique_opts()

      assert {:error, %{current_password: _message}} =
               Auth.update_user_password(
                 user,
                 "WrongPass123!",
                 "NewPass456!",
                 "NewPass456!",
                 opts
               )

      refute_received {@password_changed, ^ref, _measurements, _metadata}

      assert {:ok, _user} =
               Auth.update_user_password(
                 user,
                 "CurrentPass123!",
                 "NewPass456!",
                 "NewPass456!",
                 opts
               )

      assert_received {@password_changed, ^ref, %{count: 1}, metadata}
      assert metadata == %{}
    end
  end

  describe "email_change" do
    @email_change [:tymeslot, :auth, :email_change]

    test "a request, its confirmation and a cancellation are counted by stage" do
      user = insert(:user)
      ref = TelemetryCapture.attach([@email_change])
      opts = unique_opts()

      assert {:ok, requested, _message} =
               Auth.request_email_change(user, "changed-#{user.id}@example.com", @password, opts)

      assert_received {@email_change, ^ref, %{count: 1}, %{stage: :requested}}

      assert {:ok, _user, _message} = Auth.cancel_email_change(requested)
      assert_received {@email_change, ^ref, %{count: 1}, %{stage: :cancelled}}

      token = Token.generate()

      {:ok, _pending} =
        UserTokenQueries.request_email_change(user, "again-#{user.id}@example.com", token)

      assert {:ok, _user, _message} = Auth.verify_email_change(token, opts)
      assert_received {@email_change, ^ref, %{count: 1}, %{stage: :verified}}
    end

    test "a request for an address another account is waiting on is still counted as a request" do
      user = insert(:user)
      other = insert(:user)
      wanted = "wanted-#{user.id}@example.com"
      {:ok, _other} = UserTokenQueries.request_email_change(other, wanted, Token.generate())
      ref = TelemetryCapture.attach([@email_change])

      assert {:ok, _user, _message} =
               Auth.request_email_change(user, wanted, @password, unique_opts())

      assert_received {@email_change, ^ref, %{count: 1}, %{stage: :requested}}
      refute_received {@email_change, ^ref, _measurements, _metadata}
    end

    test "a request with the wrong password is not counted" do
      user = insert(:user)
      ref = TelemetryCapture.attach([@email_change])

      assert {:error, %{current_password: _message}} =
               Auth.request_email_change(
                 user,
                 "x-#{user.id}@example.com",
                 "WrongPass123!",
                 unique_opts()
               )

      refute_received {@email_change, ^ref, _measurements, _metadata}
    end
  end

  describe "invitation_accepted and the admin's invitations" do
    setup do
      with_scoped_config(:tymeslot, :enable_admin_ui, true)
      {:ok, admin: insert(:user, is_admin: true)}
    end

    test "invite, resend, accept and revoke are each counted", %{admin: admin} do
      ref = TelemetryCapture.attach([@admin_action, [:tymeslot, :auth, :invitation_accepted]])
      n = System.unique_integer([:positive])

      assert {:ok, user} = Invitations.invite(admin, "invite-#{n}@example.com")
      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :invite}}

      assert {:ok, _user} = Invitations.resend(admin, user.id)
      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :resend_invitation}}

      {:ok, _user, token} = AccountTokens.issue(:invitation, user)

      assert {:ok, _accepted} =
               Invitations.accept(token, "Sup3r-secret!", "Sup3r-secret!", unique_opts())

      assert_received {[:tymeslot, :auth, :invitation_accepted], ^ref, %{count: 1},
                       %{method: :password}}

      {:ok, other} = Invitations.invite(admin, "second-#{n}@example.com")
      assert {:ok, _revoked} = Invitations.revoke(admin, other.id)
      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :revoke_invitation}}
    end

    test "a resend whose email cannot be queued is not counted", %{admin: admin} do
      {:ok, user} =
        Invitations.invite(admin, "unsent-#{System.unique_integer([:positive])}@example.com")

      ref = TelemetryCapture.attach([@admin_action])

      JobRefusal.refuse_inserts(JobRefusal.action("send_account_invitation"))

      assert {:error, :email_not_sent} = Invitations.resend(admin, user.id)
      refute_received {@admin_action, ^ref, _measurements, _metadata}
    end

    test "a refused invitation counts nothing" do
      regular = insert(:user, is_admin: false)
      ref = TelemetryCapture.attach([@admin_action, @signed_up])

      assert {:error, :forbidden} = Invitations.invite(regular, "nobody@example.com")

      refute_received {@admin_action, ^ref, _measurements, _metadata}
      refute_received {@signed_up, ^ref, _measurements, _metadata}
    end
  end

  describe "admin roles" do
    setup do
      with_scoped_config(:tymeslot, :enable_admin_ui, true)
      :ok
    end

    test "promoting and demoting are counted, and promoting an admin again is not" do
      admin = insert(:user, is_admin: true)
      target = insert(:user)
      ref = TelemetryCapture.attach([@admin_action])

      assert {:ok, _user} = AdminRoles.promote(admin, target.id)
      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :promote}}

      assert {:ok, _user} = AdminRoles.promote(admin, target.id)
      refute_received {@admin_action, ^ref, _measurements, _metadata}

      assert {:ok, _user} = AdminRoles.demote(admin, target.id)
      assert_received {@admin_action, ^ref, %{count: 1}, %{action: :demote}}
    end

    test "demoting someone who is not an admin counts nothing" do
      admin = insert(:user, is_admin: true)
      target = insert(:user, is_admin: false)
      ref = TelemetryCapture.attach([@admin_action])

      assert {:ok, user} = AdminRoles.demote(admin, target.id)

      refute user.is_admin
      refute_received {@admin_action, ^ref, _measurements, _metadata}
    end

    test "a refused role change counts nothing" do
      actor = insert(:user)
      target = insert(:user)
      ref = TelemetryCapture.attach([@admin_action])

      assert {:error, :forbidden} = AdminRoles.promote(actor, target.id)
      assert {:error, :forbidden} = AdminRoles.demote(actor, target.id)

      refute_received {@admin_action, ^ref, _measurements, _metadata}
    end
  end
end
