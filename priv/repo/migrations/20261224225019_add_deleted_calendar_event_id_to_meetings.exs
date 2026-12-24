defmodule Tymeslot.Repo.Migrations.AddDeletedCalendarEventIdToMeetings do
  @moduledoc """
  Names the calendar event Tymeslot itself deleted for a meeting that still
  carries its id, so that a booking brought back is given a new event at once
  rather than a search for the old one.

  A meeting whose host has asked for a new time is in that state already, and
  is marked here. Should its deletion have failed, the event still answers to
  its id, and the update that finds it there takes the mark off again.
  """
  use Ecto.Migration

  def up do
    alter table(:meetings) do
      add :deleted_calendar_event_id, :text
    end

    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    UPDATE meetings
    SET deleted_calendar_event_id = COALESCE(NULLIF(provider_event_id, ''), calendar_uid)
    WHERE reschedule_requested_at IS NOT NULL
      AND calendar_integration_id IS NOT NULL
    """)
  end

  def down do
    alter table(:meetings) do
      # excellent_migrations:safety-assured-for-next-line column_removed
      remove :deleted_calendar_event_id
    end
  end
end
