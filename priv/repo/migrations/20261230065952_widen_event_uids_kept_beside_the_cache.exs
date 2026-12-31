defmodule Tymeslot.Repo.Migrations.WidenEventUidsKeptBesideTheCache do
  use Ecto.Migration

  # What is kept for a calendar event is filed under the uid its cached row
  # carries (`provider_calendar_events.uid`, a text column), which the client that
  # created the event chose with no length limit. In a varchar(255) column a longer
  # one fails not only its own write: looking for the uid to move what is kept to
  # it raises too, and with that the whole read of the calendar.
  #
  # Widening varchar -> text rewrites no table. `event_colour_overrides`'
  # external index is rebuilt, because it is partial on this column: one entry for
  # each event given a colour, built within the brief lock. The other indexes on
  # these columns are kept as they are.
  def change do
    alter table(:event_colour_overrides) do
      # excellent_migrations:safety-assured-for-next-line column_type_changed
      modify(:provider_uid, :text, from: :string)
    end

    alter table(:calendar_event_undelivered_updates) do
      # excellent_migrations:safety-assured-for-next-line column_type_changed
      modify(:event_uid, :text, from: :string)
    end

    alter table(:calendar_event_video_rooms) do
      # excellent_migrations:safety-assured-for-next-line column_type_changed
      modify(:event_uid, :text, from: :string)
    end
  end
end
