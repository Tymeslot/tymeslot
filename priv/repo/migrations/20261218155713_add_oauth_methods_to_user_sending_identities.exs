defmodule Tymeslot.Repo.Migrations.AddOauthMethodsToUserSendingIdentities do
  @moduledoc """
  Lets a sending identity be a connected mail account instead of an SMTP
  server: a `method`, the account's encrypted tokens, and the account they
  belong to. The server columns become nullable, since a connected account
  has none.

  Two constraints keep the methods apart: `_transport` requires exactly the
  columns of the row's own method, so switching method cannot leave the other
  one's credentials behind, and `_credentials` keeps each pair of secrets
  whole and refuses test evidence without one.
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file column_added_with_default
  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  # excellent_migrations:safety-assured-for-this-file operation_delete
  # excellent_migrations:safety-assured-for-this-file column_type_changed
  # excellent_migrations:safety-assured-for-this-file not_null_added
  # excellent_migrations:safety-assured-for-this-file column_removed
  # One row per user who set up a custom sender, so the constraints validate in
  # milliseconds, and a constant default does not rewrite the table. Every
  # existing row is an SMTP identity already held to the same server rules, so
  # none can violate the new constraints. The modified columns keep their types
  # and only drop NOT NULL; columns are removed, and NOT NULL restored, on
  # rollback alone, after the rows that would violate it are deleted.

  @table :user_sending_identities

  def up do
    alter table(@table) do
      add(:method, :string, null: false, default: "smtp")
      add(:access_token_encrypted, :binary)
      add(:refresh_token_encrypted, :binary)
      add(:token_expires_at, :utc_datetime_usec)
      add(:oauth_scope, :text)
      add(:provider_account_id, :string)
      add(:provider_account_email, :string)
      modify(:host, :string, size: 253, null: true)
      modify(:port, :integer, null: true)
      modify(:security, :string, null: true)
    end

    drop(constraint(@table, :user_sending_identities_transport))

    # SQL CHECK treats NULL as satisfied, hence IS TRUE and IS NOT NULL.
    create(
      constraint(@table, :user_sending_identities_transport,
        check: """
        CASE
          WHEN method = 'smtp' THEN
            host IS NOT NULL
            AND ((port = 465 AND security = 'implicit_tls')
              OR (port = 587 AND security = 'starttls')) IS TRUE
            AND access_token_encrypted IS NULL AND refresh_token_encrypted IS NULL
            AND token_expires_at IS NULL AND oauth_scope IS NULL
            AND provider_account_id IS NULL AND provider_account_email IS NULL
          WHEN method IN ('google', 'microsoft') THEN
            provider_account_id IS NOT NULL AND provider_account_email IS NOT NULL
            AND host IS NULL AND port IS NULL AND security IS NULL
            AND username_encrypted IS NULL AND password_encrypted IS NULL
          ELSE FALSE
        END
        """
      )
    )

    drop(constraint(@table, :user_sending_identities_credentials))

    create(
      constraint(@table, :user_sending_identities_credentials,
        check: """
        (username_encrypted IS NULL) = (password_encrypted IS NULL)
        AND (access_token_encrypted IS NULL) = (refresh_token_encrypted IS NULL)
        AND (username_encrypted IS NOT NULL OR access_token_encrypted IS NOT NULL
          OR (tested_revision IS NULL AND tested_at IS NULL))
        """
      )
    )
  end

  # A connected account has no server to fall back to, so it is removed and
  # its owner sends from the platform.
  def down do
    execute("DELETE FROM user_sending_identities WHERE method <> 'smtp'")

    drop(constraint(@table, :user_sending_identities_transport))
    drop(constraint(@table, :user_sending_identities_credentials))

    alter table(@table) do
      remove(:method)
      remove(:access_token_encrypted)
      remove(:refresh_token_encrypted)
      remove(:token_expires_at)
      remove(:oauth_scope)
      remove(:provider_account_id)
      remove(:provider_account_email)
      modify(:host, :string, size: 253, null: false)
      modify(:port, :integer, null: false)
      modify(:security, :string, null: false)
    end

    create(
      constraint(@table, :user_sending_identities_transport,
        check:
          "(port = 465 AND security = 'implicit_tls') OR (port = 587 AND security = 'starttls')"
      )
    )

    create(
      constraint(@table, :user_sending_identities_credentials,
        check:
          "(username_encrypted IS NULL) = (password_encrypted IS NULL) AND " <>
            "(username_encrypted IS NOT NULL OR (tested_revision IS NULL AND tested_at IS NULL))"
      )
    )
  end
end
