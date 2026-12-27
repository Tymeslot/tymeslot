defmodule Tymeslot.Repo.Migrations.AddDeletedCalendarEventIdToMeetings do
  @moduledoc """
  Names the calendar event Tymeslot itself deleted for a meeting that still
  carries its id, so that a booking brought back is given a new event at once
  rather than a search for the old one.

  The meetings already in that state are marked by
  `MarkEventsDeletedForNewTimes`, a migration of its own so that reading them
  all does not keep the lock this one takes on the table.
  """
  use Ecto.Migration

  def change do
    alter table(:meetings) do
      add(:deleted_calendar_event_id, :text)
    end
  end
end
