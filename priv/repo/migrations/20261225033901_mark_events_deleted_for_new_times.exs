defmodule Tymeslot.Repo.Migrations.MarkEventsDeletedForNewTimes do
  @moduledoc """
  Marks the calendar event of every meeting whose host has asked for a new
  time as deleted by Tymeslot (`deleted_calendar_event_id`), which it was when
  they asked. Should its deletion have failed, the event still answers to its
  id, and the update that finds it there takes the mark off again.

  Rolling back is a no-op: a mark made here cannot be told from one the
  application made.
  """
  use Ecto.Migration

  # Locks only the rows it writes: the few meetings waiting for a new time.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  def up do
    execute("""
    UPDATE meetings
    SET deleted_calendar_event_id = COALESCE(NULLIF(provider_event_id, ''), calendar_uid)
    WHERE reschedule_requested_at IS NOT NULL
      AND calendar_integration_id IS NOT NULL
      AND deleted_calendar_event_id IS NULL
    """)
  end

  def down, do: :ok
end
