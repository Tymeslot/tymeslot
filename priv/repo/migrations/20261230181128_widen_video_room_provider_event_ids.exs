defmodule Tymeslot.Repo.Migrations.WidenVideoRoomProviderEventIds do
  use Ecto.Migration

  # For a CalDAV event this is its address on the server, which holds the uid
  # the client that created it chose, with no length limit. In a varchar(255)
  # column a longer one raises, and the room just made for the event is left on
  # the video provider with nothing recorded to delete it by.
  #
  # Widening varchar -> text rewrites neither the table nor its index.
  def change do
    alter table(:calendar_event_video_rooms) do
      # excellent_migrations:safety-assured-for-next-line column_type_changed
      modify(:provider_event_id, :text, from: :string)
    end
  end
end
