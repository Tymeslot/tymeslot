defmodule Tymeslot.Repo.Migrations.AddPausedBySystemAtToCalendarIntegrations do
  use Ecto.Migration

  # Left null on every existing row, the inactive ones the auto-pause switched
  # off included: marking those would close booking pages that take bookings.
  def change do
    alter table(:calendar_integrations) do
      add(:paused_by_system_at, :utc_datetime)
    end
  end
end
