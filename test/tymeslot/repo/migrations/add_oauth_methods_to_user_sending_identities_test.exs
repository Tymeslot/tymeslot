defmodule Tymeslot.Repo.Migrations.AddOauthMethodsToUserSendingIdentitiesTest do
  @moduledoc "Moves stored SMTP identities over the connected-account migration and back."

  use Tymeslot.DataCase, async: false

  @moduletag :emails
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_218_155_713

  test "an SMTP identity comes through unchanged, and a connected account does not survive a rollback" do
    smtp =
      EmailSendingTestHelpers.saved_smtp_settings(insert(:user), %{
        "host" => "smtp.example.com",
        "username" => "smtp-login",
        "password" => "smtp-secret",
        "from_address" => "bookings@example.com",
        "from_name" => "Bookings"
      })

    connected = EmailSendingTestHelpers.saved_microsoft_identity(insert(:user))

    MigrationRunner.rerun!(@version)

    migrated = Repo.get!(SendingIdentitySchema, smtp.id)
    assert %{method: :smtp, host: "smtp.example.com", port: 587, security: :starttls} = migrated
    assert {migrated.revision, migrated.tested_revision} == {smtp.revision, smtp.tested_revision}

    assert SendingIdentitySchema.decrypt_credential(migrated, :password) == {:ok, "smtp-secret"}
    assert Repo.get(SendingIdentitySchema, connected.id) == nil
  end
end
