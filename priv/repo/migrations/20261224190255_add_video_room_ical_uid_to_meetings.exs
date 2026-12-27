defmodule Tymeslot.Repo.Migrations.AddVideoRoomIcalUidToMeetings do
  use Ecto.Migration

  def change do
    # The iCalendar UID of a room that is a calendar event of its own. nil for
    # any other room, and for one made before this column existed.
    alter table(:meetings) do
      add :video_room_ical_uid, :text
    end
  end
end
