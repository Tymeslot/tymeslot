defmodule Tymeslot.Repo.Migrations.WidenCalendarIcalUids do
  use Ecto.Migration

  # An iCalendar UID is whatever the client that created the event chose, with
  # no length limit, and Outlook hands on UIDs longer than 255 characters. In
  # a varchar(255) column such a UID fails the whole write: the series' rule
  # is never stored, and a video room's event is never recorded as seen.
  #
  # Widening varchar -> text is a catalogue-only change in PostgreSQL: no
  # table rewrite, no scan, only a brief metadata lock. Neither column is
  # indexed.
  def change do
    alter table(:calendar_series_rules) do
      # excellent_migrations:safety-assured-for-next-line column_type_changed
      modify(:ical_uid, :text, from: :string)
    end

    alter table(:calendar_event_video_rooms) do
      # excellent_migrations:safety-assured-for-next-line column_type_changed
      modify(:event_ical_uid, :text, from: :string)
    end
  end
end
