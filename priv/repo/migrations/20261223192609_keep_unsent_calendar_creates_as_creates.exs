defmodule Tymeslot.Repo.Migrations.KeepUnsentCalendarCreatesAsCreates do
  @moduledoc """
  Marks a queued CalDAV change as a create again where the event was never on
  the server.

  An edit of an event still waiting to be created could be stored as a queued
  update, which the server answers with "not found" on every replay, so the
  event the host made never arrives. The queue does not recreate such a row by
  itself: from the answer alone it cannot tell an event that never arrived
  from one deleted on the server.

  The row can. Tymeslot made the event, and nothing the server gives an event
  it holds was ever recorded: no address, no ETag, no iCalendar source. If the
  create did arrive after all, its replay goes on as an update.

  Left alone are events that have ended, which nobody needs in their calendar
  any more, and those a booking claims, which the queue recreates itself.

  Attempts are not reset: a row that used them all waits for the host's
  "Retry", as any other does. `down/0` restores nothing, as the rows cannot be
  told from other queued creates.
  """

  use Ecto.Migration

  # One statement over the few rows waiting in the queue, which a partial
  # match on `sync_state` keeps short. Running it again finds nothing.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed

  def up do
    execute("""
    UPDATE provider_calendar_events AS event
    SET sync_state = 'locally_created', updated_at = now() AT TIME ZONE 'UTC'
    WHERE event.sync_state = 'locally_modified'
      AND event.created_by_tymeslot
      AND coalesce(event.provider_event_id, '') = ''
      AND coalesce(event.etag, '') = ''
      AND coalesce(event.raw_ical, '') = ''
      AND (event.end_at > now() AT TIME ZONE 'UTC' OR event.end_date > CURRENT_DATE)
      AND NOT EXISTS (
        SELECT 1
        FROM meetings
        WHERE meetings.calendar_uid = event.uid OR meetings.uid = event.uid
      )
    """)
  end

  def down, do: :ok
end
