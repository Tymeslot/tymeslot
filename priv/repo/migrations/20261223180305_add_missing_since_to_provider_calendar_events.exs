defmodule Tymeslot.Repo.Migrations.AddMissingSinceToProviderCalendarEvents do
  use Ecto.Migration

  # Null on every existing row: a check outstanding now starts its count at the
  # next sync.
  def change do
    alter table(:provider_calendar_events) do
      add(:missing_since, :utc_datetime_usec)
    end
  end
end
