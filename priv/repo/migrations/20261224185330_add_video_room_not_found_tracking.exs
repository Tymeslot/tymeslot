defmodule Tymeslot.Repo.Migrations.AddVideoRoomNotFoundTracking do
  use Ecto.Migration

  def change do
    # When the integration was last connected to an account not known to be the
    # one before. nil: never since this column exists.
    alter table(:video_integrations) do
      add :account_changed_at, :utc_datetime
    end

    # Set while the host is still to be asked about a room that was not found.
    alter table(:meetings) do
      add :video_room_not_found_at, :utc_datetime
    end
  end
end
