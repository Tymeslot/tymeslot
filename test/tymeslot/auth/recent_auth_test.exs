defmodule Tymeslot.Auth.RecentAuthTest do
  @moduledoc "The recent sign-in window that guards changes able to redirect mail or credentials."

  use Tymeslot.DataCase, async: true

  @moduletag :auth
  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Auth.{RecentAuth, Session, UserSessionSchema}
  alias Tymeslot.Security.{Password, Token}
  alias Tymeslot.TestFixtures

  @password "Correct-Horse-9"

  setup do
    user = insert(:user, password_hash: Password.hash_password(@password))
    {:ok, user: user}
  end

  defp authenticated_at(token) do
    Repo.get_by!(UserSessionSchema, token_hash: Token.hash_token(token)).authenticated_at
  end

  describe "require_recent/2" do
    test "allows a session that has just signed in", %{user: user} do
      {:ok, token} = Session.create_session(user.id)

      assert %DateTime{} = authenticated_at(token)
      assert RecentAuth.require_recent(user.id, token) == :ok
    end

    test "refuses once the window has passed", %{user: user} do
      {:ok, token} = Session.create_session(user.id)
      age_sessions(user, 16)

      assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
    end

    test "follows the configured window", %{user: user} do
      {:ok, token} = Session.create_session(user.id)
      age_sessions(user, 16)
      with_scoped_config(:tymeslot, :recent_auth_window_minutes, 30)

      assert RecentAuth.require_recent(user.id, token) == :ok
    end

    test "refuses no token, an unknown one and another user's", %{user: user} do
      other = insert(:user)
      {:ok, others_token} = Session.create_session(other.id)

      for token <- [nil, "", "not-a-session"] do
        assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
      end

      assert RecentAuth.require_recent(user.id, others_token) ==
               {:error, :reauthentication_required}
    end

    test "refuses a session with no recorded authentication", %{user: user} do
      {_session, token} = TestFixtures.create_session_fixture(user)

      assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
    end
  end

  describe "confirm_password/4" do
    test "the right password restarts the window for that session only", %{user: user} do
      {:ok, token} = Session.create_session(user.id)
      {:ok, other_token} = Session.create_session(user.id)
      age_sessions(user)

      assert RecentAuth.confirm_password(user, token, @password) == :ok

      assert RecentAuth.require_recent(user.id, token) == :ok

      assert RecentAuth.require_recent(user.id, other_token) ==
               {:error, :reauthentication_required}
    end

    test "the right password moves a bcrypt account to Argon2id, a wrong one does not" do
      hash = Bcrypt.hash_pwd_salt(@password)
      user = insert(:user, password_hash: hash)
      {:ok, token} = Session.create_session(user.id)

      RecentAuth.confirm_password(user, token, "wrong-password")
      assert Repo.reload!(user).password_hash == hash

      assert RecentAuth.confirm_password(user, token, @password) == :ok
      assert "$argon2id$" <> _rest = Repo.reload!(user).password_hash

      # An open page still holds the user it loaded, with the old hash.
      assert RecentAuth.confirm_password(user, token, @password) == :ok
    end

    test "a wrong or missing password changes nothing", %{user: user} do
      {:ok, token} = Session.create_session(user.id)
      age_sessions(user)
      before = authenticated_at(token)

      assert RecentAuth.confirm_password(user, token, "wrong-password") ==
               {:error, :invalid_password}

      assert RecentAuth.confirm_password(user, token, "") == {:error, :missing_password}
      assert authenticated_at(token) == before
      assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
    end

    test "repeated attempts are rate-limited, even with the right password after", %{user: user} do
      {:ok, token} = Session.create_session(user.id)
      age_sessions(user)

      for _attempt <- 1..5 do
        assert RecentAuth.confirm_password(user, token, "wrong-password") ==
                 {:error, :invalid_password}
      end

      assert {:error, {:rate_limited, message}} =
               RecentAuth.confirm_password(user, token, @password)

      assert message =~ "password confirmations"
      assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
    end

    test "an account without a password can never confirm with one" do
      user = insert(:user, password_hash: nil, google_user_id: "g-1", provider: "google")
      {:ok, token} = Session.create_session(user.id)
      age_sessions(user)

      assert RecentAuth.confirm_password(user, token, "anything-at-all") ==
               {:error, :invalid_password}

      assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
    end

    test "a password is refused while it is not how the account confirms", %{user: user} do
      with_scoped_config(:tymeslot, :password_auth_enabled, false)
      with_scoped_config(:tymeslot, :social_auth, google_enabled: true, github_enabled: true)
      user = user |> Changeset.change(google_user_id: "g-1") |> Repo.update!()
      {:ok, token} = Session.create_session(user.id)
      age_sessions(user)

      assert RecentAuth.confirm_password(user, token, @password) ==
               {:error, :password_auth_disabled}

      assert RecentAuth.require_recent(user.id, token) == {:error, :reauthentication_required}
    end

    test "a session that has gone is reported as expired", %{user: user} do
      {:ok, token} = Session.create_session(user.id)
      Session.delete_session(token)

      assert RecentAuth.confirm_password(user, token, @password) == {:error, :session_expired}
    end
  end

  describe "confirmation_method/1" do
    test "an account with a password confirms with it", %{user: user} do
      assert RecentAuth.confirmation_method(user) == :password
    end

    test "a passwordless account is offered the enabled providers linked to it" do
      with_scoped_config(:tymeslot, :social_auth, google_enabled: true, github_enabled: true)
      user = insert(:user, password_hash: nil, google_user_id: "g-1", provider: "google")

      assert RecentAuth.confirmation_method(user) ==
               {:providers, [%{slug: "google", name: "Google"}]}
    end

    test "with password sign-in off, an account with a password confirms through its provider",
         %{user: user} do
      with_scoped_config(:tymeslot, :password_auth_enabled, false)
      with_scoped_config(:tymeslot, :social_auth, google_enabled: true, github_enabled: true)
      user = user |> Changeset.change(google_user_id: "g-1") |> Repo.update!()

      assert RecentAuth.confirmation_method(user) ==
               {:providers, [%{slug: "google", name: "Google"}]}
    end

    test "with password sign-in off, an account with only a password still confirms with it",
         %{user: user} do
      with_scoped_config(:tymeslot, :password_auth_enabled, false)

      assert RecentAuth.confirmation_method(user) == :password
    end

    test "a passwordless account whose provider is switched off has no route" do
      with_scoped_config(:tymeslot, :social_auth, google_enabled: false, github_enabled: true)
      user = insert(:user, password_hash: nil, google_user_id: "g-1", provider: "google")

      assert RecentAuth.confirmation_method(user) == :unavailable
    end
  end
end
