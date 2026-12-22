defmodule Tymeslot.Repo.Migrations.AddReauthCauseToCalendarIntegrations do
  use Ecto.Migration

  @moduledoc """
  Records why an integration was flagged `needs_reauth`, one of
  `Tymeslot.Integrations.Shared.ReauthHandling`'s causes. Integrations flagged
  before this migration have none until the next check flags them again.
  """

  def change do
    alter table(:calendar_integrations) do
      add(:reauth_cause, :string)
    end
  end
end
