defmodule Tymeslot.Repo.Migrations.AddUnannouncedChangeSeenAtToCalendarIntegrations do
  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      add :unannounced_change_seen_at, :utc_datetime
    end
  end
end
