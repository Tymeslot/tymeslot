defmodule Tymeslot.Auth.UserQueriesTest do
  @moduledoc false

  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :queries

  alias Tymeslot.Auth.{UserQueries, UserSchema}
  alias Tymeslot.Repo

  describe "social authentication security" do
    test "prevents provider impersonation with strict matching" do
      insert(:user, provider: "google", provider_uid: "google-123")

      # Wrong provider
      assert {:error, :not_found} == UserQueries.get_user_by_provider("facebook", "google-123")
      # Wrong uid
      assert {:error, :not_found} == UserQueries.get_user_by_provider("google", "facebook-123")
    end
  end

  describe "get_user_by_email/2" do
    test "normalises case and surrounding whitespace before the lookup" do
      user = insert(:user, email: "test@example.com")

      # A social provider handing back a differently-cased or padded address
      # must still find the account, otherwise a second one would be created
      # for the same person and the lower(email) unique index would reject it.
      assert {:ok, %{id: id}} = UserQueries.get_user_by_email("TEST@Example.com")
      assert id == user.id
      assert {:ok, %{id: ^id}} = UserQueries.get_user_by_email("  test@example.com  ")
    end
  end

  describe "user registration security" do
    test "prevents duplicate email registrations" do
      insert(:user, email: "existing@example.com")

      duplicate_attempt = %{
        email: "existing@example.com",
        password: "Password123!",
        password_confirmation: "Password123!"
      }

      {:error, changeset} = UserQueries.create_user(duplicate_attempt)
      assert "has already been taken" in errors_on(changeset).email
    end

    test "securely hashes passwords during registration" do
      attrs = %{
        email: "secure@example.com",
        password: "SecurePassword123!",
        password_confirmation: "SecurePassword123!",
        name: "Secure User"
      }

      {:ok, user} = UserQueries.create_user(attrs)

      # Password should be hashed, not stored in plain text
      assert user.password_hash
      refute user.password_hash == "SecurePassword123!"
    end
  end

  describe "social registration security" do
    test "prevents provider account hijacking" do
      insert(:user, provider: "google", provider_uid: "existing-123")

      hijack_attempt = %{
        email: "hacker@example.com",
        provider: "google",
        provider_uid: "existing-123"
      }

      {:error, changeset} = UserQueries.create_social_user(hijack_attempt)
      assert "has already been taken" in errors_on(changeset).provider
    end
  end

  describe "record_detected_locale/2" do
    test "stores the language on that user alone, without touching their choice" do
      user = insert(:user, locale: "fr")
      other = insert(:user)

      assert %{detected_locale: "de", locale: "fr"} =
               UserQueries.record_detected_locale(user, "de")

      assert %{detected_locale: "de", locale: "fr"} = Repo.reload!(user)
      assert Repo.reload!(other).detected_locale == nil
    end

    test "keeps the recorded language for none, or one the interface is not offered in" do
      user = insert(:user, detected_locale: "de")

      for locale <- [nil, "xx", "nl"] do
        assert UserQueries.record_detected_locale(user, locale).detected_locale == "de"
        assert Repo.reload!(user).detected_locale == "de"
      end
    end

    test "writes nothing when the language is the one already recorded" do
      user = insert(:user, detected_locale: "de")
      # Differs from the struct's value, so a write would show.
      Repo.update_all(UserSchema, set: [detected_locale: "fr"])

      UserQueries.record_detected_locale(user, "de")

      assert Repo.reload!(user).detected_locale == "fr"
    end
  end

  describe "replace_password_hash/3" do
    test "swaps the hash the caller read, without touching updated_at" do
      user = insert(:user, password_hash: "old", updated_at: ~U[2026-01-01 00:00:00Z])

      assert :ok == UserQueries.replace_password_hash(user.id, "old", "new")

      reloaded = Repo.reload!(user)
      assert reloaded.password_hash == "new"
      assert reloaded.updated_at == user.updated_at
    end

    test "leaves a password changed meanwhile, and other accounts, alone" do
      user = insert(:user, password_hash: "changed meanwhile")
      other = insert(:user, password_hash: "old")

      assert :ok == UserQueries.replace_password_hash(user.id, "old", "new")

      assert Repo.reload!(user).password_hash == "changed meanwhile"
      assert Repo.reload!(other).password_hash == "old"
    end
  end

  describe "touch_last_active_at/1" do
    test "stamps last_active_at for the user" do
      user = insert(:user)
      assert is_nil(user.last_active_at)

      assert :ok == UserQueries.touch_last_active_at(user.id)

      assert %DateTime{} = Repo.reload!(user).last_active_at
    end

    test "only touches the given user" do
      user = insert(:user)
      other = insert(:user)

      UserQueries.touch_last_active_at(user.id)

      assert is_nil(Repo.reload!(other).last_active_at)
    end
  end
end
