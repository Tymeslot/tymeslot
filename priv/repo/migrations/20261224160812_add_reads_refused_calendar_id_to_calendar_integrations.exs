defmodule Tymeslot.Repo.Migrations.AddReadsRefusedCalendarIdToCalendarIntegrations do
  @moduledoc """
  Records which calendar a CalDAV server will not let Tymeslot read, while
  that calendar blocks times and so closes the booking page, and when its host
  was emailed about it. The next sync of each integration fills it in.
  """

  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      add(:reads_refused_calendar_id, :text)
      add(:reads_refused_told_at, :utc_datetime)
    end
  end
end
