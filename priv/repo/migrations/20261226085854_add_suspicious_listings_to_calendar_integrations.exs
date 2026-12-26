defmodule Tymeslot.Repo.Migrations.AddSuspiciousListingsToCalendarIntegrations do
  @moduledoc """
  Remembers, per CalDAV calendar, since when its listings have looked like a
  failed read, so that the wait before their deletions are believed runs from
  the first of them. The next full listing of each calendar fills it in.
  """
  use Ecto.Migration

  @spec change() :: any()
  def change do
    alter table(:calendar_integrations) do
      add(:suspicious_listings, :map)
    end
  end
end
