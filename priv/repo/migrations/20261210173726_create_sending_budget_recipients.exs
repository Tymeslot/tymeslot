defmodule Tymeslot.Repo.Migrations.CreateSendingBudgetRecipients do
  @moduledoc """
  One row per address an account has been charged to email about a
  calendar event (`Tymeslot.AccountLimits.SendingBudget`), so that a later
  update or cancellation about that event to the same address is not
  charged again, while one to an address the account never paid to invite
  to it is.

  Neither the address nor the event is stored in clear: the address is
  kept as a SHA-256 hash of its trimmed, lower-cased form, and the event as
  a hash of its uid. Such a hash can still be checked against a known
  address by hashing it the same way.

  The next migration fills the table for the guests of the events already
  cached, whom the accounts invited, or were told about, before it existed.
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
      add :event_hash, :binary, null: false
      add :address_hash, :binary, null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:sending_budget_recipients, [:user_id, :event_hash, :address_hash])
  end
end
