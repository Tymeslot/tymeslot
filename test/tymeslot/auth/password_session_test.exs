defmodule Tymeslot.Auth.PasswordSessionTest do
  use Tymeslot.DataCase, async: true

  @moduletag :auth

  import Tymeslot.Factory

  alias Ecto.Changeset

  alias Tymeslot.Auth.{
    AccountTokens,
    Authentication,
    PasswordReset,
    PasswordUpdate,
    Session,
    UserSchema,
    UserSessionSchema
  }

  alias Tymeslot.Repo
  alias Tymeslot.Security.Password
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture

  @old "OldPassword123!"
  @new "NewPassword456!"
  @client [ip: "203.0.113.9", user_agent: "test"]

  setup do
    %{user: insert(:user, password_hash: Password.hash_password(@old))}
  end

  describe "create_password_session/3" do
    test "signs in while the password is still the account's", %{user: user} do
      assert {:ok, token} = Session.create_password_session(user, @old, @client)
      assert Session.get_user_by_token(token).id == user.id
    end

    test "answers a password changed since it was verified as a wrong one", %{user: user} do
      assert {:ok, verified, _message} =
               Authentication.authenticate_user(user.email, @old, @client)

      store_hash(user, Password.hash_password(@new))

      LogCapture.attach(scope: :test)

      assert {:error, :invalid_password, message} =
               Session.create_password_session(verified, @old, @client)

      assert_receive {:captured_log, %{meta: %{event_type: "authentication_failure"} = meta}}
      assert meta.user_id == user.id

      assert {:error, :invalid_password, ^message} =
               Authentication.authenticate_user(user.email, "WrongPassword1!", @client)

      assert Repo.aggregate(UserSessionSchema, :count) == 0
    end

    # A login replaces an outdated hash before the session is created, with the
    # verified user still carrying the one it replaced.
    test "accepts a new hash of the same password", %{user: user} do
      store_hash(user, Bcrypt.hash_pwd_salt(@old))

      assert {:ok, verified, _message} =
               Authentication.authenticate_user(user.email, @old, @client)

      assert Repo.reload!(user).password_hash != verified.password_hash

      assert {:ok, _token} = Session.create_password_session(verified, @old, @client)
    end

    test "keeps the browser's earlier session when it refuses", %{user: user} do
      {:ok, earlier} = Session.create_session(insert(:user).id)
      store_hash(user, Password.hash_password(@new))

      assert {:error, :invalid_password, _message} =
               Session.create_password_session(user, @old, replacing: earlier)

      assert Session.get_user_by_token(earlier)
    end
  end

  # A crash after the commit must not leave the old sessions valid, so they go
  # in the transaction that stores the new password.
  describe "the account's sessions are deleted in the transaction of" do
    setup %{user: user} do
      {:ok, _token} = Session.create_session(user.id)
      test_pid = self()

      TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event, _measured, meta ->
        if meta[:source] == "user_sessions" and String.starts_with?(meta[:query], "DELETE"),
          do: send(test_pid, {:sessions_deleted, Repo.in_transaction?()})
      end)

      :ok
    end

    test "a password reset", %{user: user} do
      {:ok, _user, token} = AccountTokens.issue(:reset, user)

      assert {:ok, _user, _message} = PasswordReset.reset_password(token, @new, @new, @client)
      assert_received {:sessions_deleted, true}
    end

    test "a password change", %{user: user} do
      assert {:ok, _user} =
               PasswordUpdate.update_user_password(user, @old, @new, @new, @client)

      assert_received {:sessions_deleted, true}
    end
  end

  defp store_hash(user, hash) do
    UserSchema
    |> Repo.get!(user.id)
    |> Changeset.change(password_hash: hash)
    |> Repo.update!()
  end
end
