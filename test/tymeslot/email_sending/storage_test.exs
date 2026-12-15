defmodule Tymeslot.EmailSending.StorageTest do
  @moduledoc "Verifies SMTP credential rotation and database ownership invariants."

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :integration

  alias Tymeslot.CredentialReencryption
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.LegacyCiphertext

  test "the rotation sweep migrates both SMTP secrets and can be resumed" do
    settings = insert_settings(insert(:user))

    assert {:ok, %{tables: %{"user_sending_identities" => stats}}} = CredentialReencryption.run()
    assert stats.migrated_values == 2

    migrated = Repo.get!(SendingIdentitySchema, settings.id)
    assert Encryption.current?(migrated.username_encrypted, context(migrated.user_id, :username))
    assert Encryption.current?(migrated.password_encrypted, context(migrated.user_id, :password))

    assert SendingIdentitySchema.decrypt_credential(migrated, :username) ==
             {:ok, "legacy-smtp-user"}

    assert SendingIdentitySchema.decrypt_credential(migrated, :password) ==
             {:ok, "legacy-smtp-password"}

    assert {:ok, %{tables: %{"user_sending_identities" => %{migrated_values: 0}}}} =
             CredentialReencryption.run()
  end

  test "the database refuses activation without test evidence" do
    user = insert(:user)

    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_activation/, fn ->
      insert_settings(user, enabled: true)
    end
  end

  test "the database refuses one credential without the other" do
    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_credentials/, fn ->
      insert_settings(insert(:user), username_encrypted: nil)
    end
  end

  test "the database refuses test evidence without credentials" do
    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_credentials/, fn ->
      insert_settings(insert(:user),
        username_encrypted: nil,
        password_encrypted: nil,
        tested_revision: 1,
        tested_at: DateTime.utc_now()
      )
    end
  end

  test "the database keeps an identity whose credentials were purged" do
    settings =
      insert_settings(insert(:user),
        username_encrypted: nil,
        password_encrypted: nil,
        tested_revision: nil,
        tested_at: nil
      )

    assert %{username_encrypted: nil} = Repo.get!(SendingIdentitySchema, settings.id)
  end

  test "the database refuses two identities for the same user" do
    user = insert(:user)
    insert_settings(user)

    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_user_id_index/, fn ->
      insert_settings(user)
    end
  end

  test "account deletion removes the settings and both encrypted credentials" do
    user = insert(:user)
    settings = insert_settings(user)
    Repo.delete!(user)
    assert Repo.get(SendingIdentitySchema, settings.id) == nil
  end

  defp context(user_id, field),
    do: "user_sending_identities:#{field}:#{user_id}:587:smtp.example.com"

  defp insert_settings(user, overrides \\ []) do
    %SendingIdentitySchema{
      user_id: user.id,
      host: "smtp.example.com",
      port: 587,
      security: :starttls,
      username_encrypted:
        LegacyCiphertext.encrypt("legacy-smtp-user", context(user.id, :username)),
      password_encrypted:
        LegacyCiphertext.encrypt("legacy-smtp-password", context(user.id, :password)),
      from_address: "bookings@example.com",
      from_name: "Bookings"
    }
    |> struct!(overrides)
    |> Repo.insert!()
  end
end
