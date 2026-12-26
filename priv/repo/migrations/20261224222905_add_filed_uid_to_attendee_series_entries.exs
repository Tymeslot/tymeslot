defmodule Tymeslot.Repo.Migrations.AddFiledUidToAttendeeSeriesEntries do
  use Ecto.Migration

  # The UID the provider files an entry's event under, where a move to
  # another calendar gave it one other than the UID the guests hold it by
  # (`entry_uid`). NULL, as every existing row is, where the two are the same.
  def change do
    alter table(:attendee_series_entries) do
      add(:filed_uid, :text)
    end
  end
end
