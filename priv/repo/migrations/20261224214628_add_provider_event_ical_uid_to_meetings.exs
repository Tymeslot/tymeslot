defmodule Tymeslot.Repo.Migrations.AddProviderEventIcalUidToMeetings do
  use Ecto.Migration

  def change do
    # The iCalendar UID the provider gave the booking's event, where it gives
    # events an id of its own. nil for an event written before this column
    # existed.
    alter table(:meetings) do
      add :provider_event_ical_uid, :text
    end
  end
end
