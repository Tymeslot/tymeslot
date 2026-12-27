defmodule Tymeslot.Repo.Migrations.AddItemsUnlistedAtToCalendarIntegrations do
  @moduledoc """
  Records when the last full read of an Exchange mailbox's items met a day the
  server would not list in full. The next full read of each integration, at
  most a day away, fills it in.
  """
  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      add(:items_unlisted_at, :utc_datetime)
    end
  end
end
