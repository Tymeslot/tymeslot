defmodule Tymeslot.Repo.Migrations.AddSwitchedOnAtToCalendarIntegrations do
  use Ecto.Migration

  # Null on every existing row: when one was last switched on is not known, and
  # none holds events kept from before that.
  def change do
    alter table(:calendar_integrations) do
      add(:switched_on_at, :utc_datetime_usec)
    end
  end
end
