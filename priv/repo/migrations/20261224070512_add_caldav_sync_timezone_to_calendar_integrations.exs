defmodule Tymeslot.Repo.Migrations.AddCaldavSyncTimezoneToCalendarIntegrations do
  use Ecto.Migration

  # An event that names no zone is placed on its owner's clock. The rows cached
  # for such events hold the hour read as UTC, and an incremental sync only
  # hears of an event once it changes, so they would keep it for good.
  # Forgetting the tokens makes the next sync of each CalDAV calendar read it
  # in full, once. The column records the owner's timezone those reads were made
  # in, for the same to happen when it changes.
  def change do
    alter table(:calendar_integrations) do
      add(:caldav_sync_timezone, :string)
    end

    # One row per connected calendar, so the update is short.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute(
      "UPDATE calendar_integrations SET caldav_sync_tokens = '{}' WHERE caldav_sync_tokens <> '{}'",
      "SELECT 1"
    )
  end
end
