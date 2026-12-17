defmodule Tymeslot.Repo.Migrations.CreateSendingBudgetRefusedBookings do
  @moduledoc """
  One row per account whose sending budget refused a booking on its pages
  (`Tymeslot.AccountLimits.SendingBudget.RefusedBookings`): how many since the
  owner last dismissed the dashboard notice about them, when the latest was,
  and when the owner was last emailed about them.
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file index_not_concurrently
  # excellent_migrations:safety-assured-for-this-file column_reference_added
  # excellent_migrations:safety-assured-for-this-file column_added_with_default
  #
  # The table is created in this same migration and is empty, so the index,
  # the foreign key and the default apply instantly and nothing can be
  # blocked.

  def change do
    create table(:sending_budget_refused_bookings) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :refused_count, :integer, null: false, default: 0
      add :last_refused_at, :utc_datetime, null: false
      add :notified_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:sending_budget_refused_bookings, [:user_id])
  end
end
