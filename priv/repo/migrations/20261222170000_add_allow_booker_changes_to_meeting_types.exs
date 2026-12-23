defmodule Tymeslot.Repo.Migrations.AddAllowBookerChangesToMeetingTypes do
  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file column_added_with_default
  # A constant default is a catalogue-only change on Postgres 11+, and existing
  # rows read true, which keeps every booker's cancel and reschedule links.
  def change do
    alter table(:meeting_types) do
      add(:allow_booker_changes, :boolean, null: false, default: true)
    end
  end
end
