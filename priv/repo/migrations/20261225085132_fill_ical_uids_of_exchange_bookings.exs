defmodule Tymeslot.Repo.Migrations.FillIcalUidsOfExchangeBookings do
  @moduledoc """
  Gives every upcoming booking on an Exchange calendar the iCalendar UID of its
  event (`provider_event_ical_uid`), read from the event's cached row. A booking
  is given it when its event is written, but one written before the column
  existed has it only there, and the row goes with the first sync that finds the
  event moved to another calendar: just when the UID is needed to look for it.

  An event cached under its own id has no known UID, and an occurrence is cached
  under one that is not its own. Both are left out, as is a booking that is over.

  Rolling back is a no-op: a UID filled in here cannot be told from one the
  application wrote.
  """
  use Ecto.Migration

  # Locks only the rows it writes: the upcoming bookings on Exchange calendars.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  def up do
    execute("""
    UPDATE meetings AS m
    SET provider_event_ical_uid = e.uid
    FROM provider_calendar_events AS e
    JOIN calendar_integrations AS i ON i.id = e.calendar_integration_id
    WHERE i.provider = 'exchange'
      AND m.calendar_integration_id = e.calendar_integration_id
      AND m.provider_event_id = e.provider_event_id
      AND m.provider_event_ical_uid IS NULL
      AND m.end_time > (NOW() AT TIME ZONE 'UTC')
      AND e.provider_event_id <> ''
      AND e.uid <> e.provider_event_id
      AND e.recurring_event_id IS NULL
    """)
  end

  def down, do: :ok
end
