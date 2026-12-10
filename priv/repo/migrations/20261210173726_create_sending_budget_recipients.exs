defmodule Tymeslot.Repo.Migrations.CreateSendingBudgetRecipients do
  @moduledoc """
  One row per address an account has been charged to email
  (`Tymeslot.Security.SendingBudget`), so that a later update, reminder or
  cancellation to the same address is not charged again, while one to an
  address the account never paid to invite is.

  The address is kept only as a SHA-256 hash of its trimmed, lower-cased
  form: the table answers whether an address was charged, never which
  addresses were.

  The table starts empty, so the first notice an account sends after it
  exists to people it invited before charges them once.
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file index_not_concurrently
  # excellent_migrations:safety-assured-for-this-file column_reference_added
  #
  # The table is created in this same migration and is empty, so the index
  # and the foreign key build instantly and nothing can be blocked.

  def change do
    create table(:sending_budget_recipients) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :address_hash, :binary, null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:sending_budget_recipients, [:user_id, :address_hash])
  end
end
