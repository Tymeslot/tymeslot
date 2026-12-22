defmodule Tymeslot.Repo.Migrations.RaiseMinimumNoticeLimitTo90Days do
  use Ecto.Migration

  # A meeting type may ask for up to 90 days (2160 hours) of notice, the bound
  # `Tymeslot.Validation.Constraints` sets. `availability_schedules` has no
  # check constraint on its own notice, so only this one is replaced.
  #
  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  #
  # The new range contains the old one, so every existing row satisfies it.
  # Migrations run offline, before the app starts, so the lock the validation
  # takes blocks no live traffic.

  @name :meeting_types_min_advance_hours_range

  def up do
    drop constraint(:meeting_types, @name)

    create constraint(:meeting_types, @name,
             check: "min_advance_hours IS NULL OR min_advance_hours BETWEEN 0 AND 2160"
           )
  end

  # A longer notice does not fit the 168-hour range: it becomes the longest
  # that does.
  def down do
    drop constraint(:meeting_types, @name)

    execute "UPDATE meeting_types SET min_advance_hours = 168 WHERE min_advance_hours > 168"

    create constraint(:meeting_types, @name,
             check: "min_advance_hours IS NULL OR min_advance_hours BETWEEN 0 AND 168"
           )
  end
end
