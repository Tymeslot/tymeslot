defmodule Tymeslot.Repo.Migrations.ClearPasswordCalendarsFlaggedForARefusedWrite do
  @moduledoc """
  Puts back into use the calendars that sign in with a password (CalDAV and
  its variants, Exchange) and were marked for reconnection because their
  server refused a single booking.

  Such a refusal no longer marks them: their syncs use the same login, and
  mark them once it has been refused a few times in a row. But a marked one is
  not synced, so without this it would take no bookings until its owner
  reconnected it, whether or not the login works.

  One marked before `reauth_cause` was recorded is known by the text stored
  with the mark. A calendar marked for any other cause stays marked, and so do
  Google and Outlook ones, whose grant may cover reading alone.

  A login that really is refused is marked again by the next few syncs.
  `reauth_flagged_at` stays, as it does when a sync clears the mark.
  """

  use Ecto.Migration

  def up do
    # One statement over the few marked rows. Running it again finds none.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    UPDATE calendar_integrations
    SET needs_reauth = false,
        reauth_cause = NULL,
        sync_error = NULL
    WHERE needs_reauth
      AND provider NOT IN ('google', 'outlook')
      AND (
        reauth_cause = 'write_unauthorized'
        OR (
          reauth_cause IS NULL
          AND sync_error LIKE 'Your calendar connection does not allow Tymeslot to add bookings to it.%'
        )
      )
    """)
  end

  # Which calendars were marked is not kept.
  def down, do: :ok
end
