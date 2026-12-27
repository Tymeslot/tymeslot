defmodule Tymeslot.Repo.Migrations.AddSyncCancelsBookingToProviderCalendarEvents do
  use Ecto.Migration

  # Whether the delete queued on the row is the host's own delete of a
  # booking's calendar copy, which cancels the booking once the server has
  # carried it out. The queue holds deletes of other events too, and ones that
  # follow a change Tymeslot made to a booking.
  @spec change() :: any()
  def change do
    alter table(:provider_calendar_events) do
      # False for every existing row, so a delete queued before the column
      # existed removes its event and cancels nothing. Postgres 11+ records a
      # non-volatile default in the catalogue instead of rewriting the table,
      # so the lock covers a catalogue update only.
      # excellent_migrations:safety-assured-for-next-line column_added_with_default
      add(:sync_cancels_booking, :boolean, null: false, default: false)
    end
  end
end
