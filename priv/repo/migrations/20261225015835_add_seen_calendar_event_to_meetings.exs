defmodule Tymeslot.Repo.Migrations.AddSeenCalendarEventToMeetings do
  @moduledoc """
  Names the calendar event a meeting is known to have had, and the one whose
  loss its host has been told of.

  Both stay empty for the meetings that exist: their event may have been
  deleted or moved long ago, and a sync that finds it missing must not cancel
  the booking as if that had just happened.
  """
  use Ecto.Migration

  def change do
    alter table(:meetings) do
      add :seen_calendar_event_id, :text
      add :missing_event_notice, :text
    end
  end
end
