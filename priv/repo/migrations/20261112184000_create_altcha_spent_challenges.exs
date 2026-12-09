defmodule Tymeslot.Repo.Migrations.CreateAltchaSpentChallenges do
  use Ecto.Migration

  def change do
    create table(:altcha_spent_challenges, primary_key: false) do
      add :signature, :string, primary_key: true, size: 128
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end

    # Table is created in this migration and empty, so a plain index is safe.
    # excellent_migrations:safety-assured-for-next-line index_not_concurrently
    create index(:altcha_spent_challenges, [:expires_at])
  end
end
