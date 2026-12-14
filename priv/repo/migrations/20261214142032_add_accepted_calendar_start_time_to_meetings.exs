defmodule Tymeslot.Repo.Migrations.AddAcceptedCalendarStartTimeToMeetings do
  @moduledoc """
  Records a start, other than the meeting's own, that its calendar event
  already showed when the calendar holding it was first read, so that later
  syncs take it as the starting point rather than as a move to report.

  NULL, the state of every existing row, means no such start was accepted:
  a calendar start that differs from the meeting's is a move. There is
  nothing to backfill.
  """
  use Ecto.Migration

  def change do
    alter table(:meetings) do
      add(:accepted_calendar_start_time, :utc_datetime)
    end
  end
end
