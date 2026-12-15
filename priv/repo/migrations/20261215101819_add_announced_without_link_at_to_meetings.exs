defmodule Tymeslot.Repo.Migrations.AddAnnouncedWithoutLinkAtToMeetings do
  @moduledoc """
  Marks a meeting whose people were told about it while its video room did
  not exist yet, so the room's link is emailed to them once it does.

  The upcoming bookings already in that state are marked here: they were
  announced, are still waiting for a room, and whatever creates it would
  otherwise leave their guests without the link. The mark sends nothing on
  its own, only the room being attached does.

  Left unmarked:

    * a solo booking with no `announced_at`, whose room job still holds its
      confirmation and will send it with the link;
    * the sessions of a booking series, whose confirmation says the link
      comes with the reminder.
  """
  use Ecto.Migration

  def up do
    alter table(:meetings) do
      add(:announced_without_link_at, :utc_datetime)
    end

    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    UPDATE meetings
    SET announced_without_link_at = date_trunc('second', timezone('UTC', now()))
    WHERE status = 'confirmed'
      AND reschedule_requested_at IS NULL
      AND start_time > timezone('UTC', now())
      AND video_integration_id IS NOT NULL
      AND video_room_id IS NULL
      AND series_id IS NULL
      AND (announced_at IS NOT NULL OR capacity > 1)
    """)
  end

  def down do
    alter table(:meetings) do
      # excellent_migrations:safety-assured-for-next-line column_removed
      remove(:announced_without_link_at)
    end
  end
end
