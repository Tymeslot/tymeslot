defmodule Tymeslot.Repo.Migrations.AddWritesRefusedAtToCalendarIntegrations do
  @moduledoc """
  Records when a Google or Outlook calendar refused to let a booking be
  written, and which calendar did, apart from `reauth_cause`, which a later
  diagnosis replaces.

  An integration already flagged for that is given the time it was flagged,
  so that its next completed sync does not put it back into booking. Which
  calendar refused was not recorded for it, and stays null.
  """

  use Ecto.Migration

  # One statement over the few integrations flagged for this cause. Running
  # it again finds nothing.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed

  # Only a rollback removes the columns, once the code reading them is gone.
  # excellent_migrations:safety-assured-for-this-file column_removed

  def up do
    alter table(:calendar_integrations) do
      add(:writes_refused_at, :utc_datetime)
      add(:writes_refused_calendar_id, :string)
    end

    execute("""
    UPDATE calendar_integrations
    SET writes_refused_at = coalesce(reauth_flagged_at, now() AT TIME ZONE 'UTC')
    WHERE needs_reauth
      AND reauth_cause = 'write_unauthorized'
      AND provider IN ('google', 'outlook')
      AND writes_refused_at IS NULL
    """)
  end

  def down do
    alter table(:calendar_integrations) do
      remove(:writes_refused_calendar_id)
      remove(:writes_refused_at)
    end
  end
end
