defmodule Tymeslot.Repo.Migrations.AddProviderTenantIdToCalendarIntegrations do
  @moduledoc """
  The Microsoft Entra tenant an Outlook integration's account belongs to, from
  the id token's `tid` claim. A personal Microsoft account's is the consumer
  tenant, which is never granted access to calendars shared with the account.
  Existing rows read back nil until their next connection or reconnection
  records it.
  """

  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      add(:provider_tenant_id, :string)
    end
  end
end
