defmodule Tymeslot.Repo.Migrations.AddHeldByToAttendeeSeriesEntries do
  use Ecto.Migration

  # The addresses of the guests who hold the entry, since an email about one
  # occurrence can go to one guest alone. NULL, as every existing row is,
  # where nobody recorded who does: every guest of the event may.
  def change do
    alter table(:attendee_series_entries) do
      add(:held_by, {:array, :text})
    end
  end
end
