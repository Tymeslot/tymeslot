defmodule Tymeslot.EmailSending.StorageTest do
  @moduledoc """
  Verifies credential rotation, and what the database itself refuses: a row
  holding less than its own method needs, or anything of the other method's.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :integration

  alias Ecto.Changeset
  alias Tymeslot.CredentialReencryption
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.EmailSendingTestHelpers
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

  # A CHECK passes on NULL, so each server column is dropped on its own.
  for column <- [:host, :port, :security] do
    test "the database refuses an SMTP identity without its #{column}" do
      assert_raise Ecto.ConstraintError, ~r/user_sending_identities_transport/, fn ->
        insert_settings(insert(:user), [{unquote(column), nil}])
      end
    end
  end

  test "the database refuses an SMTP identity on a port its security does not use" do
    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_transport/, fn ->
      insert_settings(insert(:user), port: 465)
    end
  end

  for {column, value} <- [
        access_token_encrypted: "token",
        refresh_token_encrypted: "token",
        token_expires_at: ~U[2026-12-18 12:00:00.000000Z],
        oauth_scope: "Mail.Send",
        provider_account_id: "account",
        provider_account_email: "host@example.com"
      ] do
    test "the database refuses an SMTP identity holding a #{column}" do
      assert_raise Ecto.ConstraintError, ~r/user_sending_identities_/, fn ->
        insert_settings(insert(:user), [{unquote(column), unquote(Macro.escape(value))}])
      end
    end
  end

  for {column, value} <- [
        host: "smtp.example.com",
        port: 587,
        security: :starttls,
        provider_account_email: nil
      ] do
    test "the database refuses a Microsoft identity with #{column} #{inspect(value)}" do
      assert_raise Ecto.ConstraintError, ~r/user_sending_identities_transport/, fn ->
        EmailSendingTestHelpers.saved_microsoft_identity(insert(:user), [
          {unquote(column), unquote(value)}
        ])
      end
    end
  end

  test "the database refuses a Microsoft identity keeping SMTP credentials" do
    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_transport/, fn ->
      EmailSendingTestHelpers.saved_microsoft_identity(insert(:user),
        username_encrypted: "login",
        password_encrypted: "password"
      )
    end
  end

  test "the database refuses one token without the other" do
    identity = EmailSendingTestHelpers.saved_microsoft_identity(insert(:user))

    assert_raise Ecto.ConstraintError, ~r/user_sending_identities_credentials/, fn ->
      identity |> Changeset.change(refresh_token_encrypted: nil) |> Repo.update!()
    end
  end

  test "a token does not decrypt on a row of another owner or account" do
    identity = EmailSendingTestHelpers.saved_microsoft_identity(insert(:user))

    assert SendingIdentitySchema.decrypt_token(identity, :access_token) ==
             {:ok, "stored-access-token"}

    for moved <- [
          %{identity | user_id: identity.user_id + 1},
          %{identity | provider_account_id: "another-account"}
        ] do
      refute match?({:ok, _token}, SendingIdentitySchema.decrypt_token(moved, :access_token))
    end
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
