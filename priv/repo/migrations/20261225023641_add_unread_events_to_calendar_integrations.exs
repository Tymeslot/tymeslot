defmodule Tymeslot.Repo.Migrations.AddUnreadEventsToCalendarIntegrations do
  @moduledoc """
  Remembers, per calendar, that its last sync met events it could not read, so
  that the notice about them outlasts syncs that find nothing changed. The next
  full read of each calendar fills it in.
  """
  use Ecto.Migration

  @spec change() :: any()
  def change do
    alter table(:calendar_integrations) do
      add(:unread_events, :map)
    end
  end
end
