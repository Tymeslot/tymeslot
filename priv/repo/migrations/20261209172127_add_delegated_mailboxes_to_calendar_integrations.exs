defmodule Tymeslot.Repo.Migrations.AddDelegatedMailboxesToCalendarIntegrations do
  @moduledoc """
  The addresses of other people's mailboxes whose calendars an Exchange login
  can open, entered by the host. Existing rows read back with an empty list:
  no integration lists another mailbox until its owner says so.
  """

  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      # Postgres applies a constant default as table metadata, with no rewrite
      # and no long lock, and every existing row reads back `[]`, so the NOT
      # NULL has nothing to backfill.
      # excellent_migrations:safety-assured-for-next-line column_added_with_default
      add(:delegated_mailboxes, {:array, :string}, null: false, default: [])
    end
  end
end
