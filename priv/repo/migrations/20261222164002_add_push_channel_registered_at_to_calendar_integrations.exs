defmodule Tymeslot.Repo.Migrations.AddPushChannelRegisteredAtToCalendarIntegrations do
  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      add :push_channel_registered_at, :utc_datetime
    end
  end
end
