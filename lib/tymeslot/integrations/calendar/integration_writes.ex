defmodule Tymeslot.Integrations.Calendar.IntegrationWrites do
  @moduledoc """
  Writes a change to a stored calendar integration.

  `Tymeslot.Integrations.Calendar.Management` delegates its update here; the
  code below the context (the calendar selection, the booking calendar, the
  providers that store what they discover) calls this module directly, so it
  never reaches up into the context to save what it works on.
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.HealthCheck.UserRecovery

  @doc """
  Updates a calendar integration.

  When the attrs carry credentials, i.e. the owner has supplied fresh ones via
  a reconnect form, `needs_reauth` is cleared, the integration's health state
  row is reset, and an immediate verification probe is enqueued so the in-app
  badge clears without waiting up to an hour for the next scheduled probe.
  """
  @spec update(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update(integration, attrs) do
    if credentials_in_attrs?(attrs) do
      update_with_credentials(integration, attrs)
    else
      CalendarIntegrationQueries.update(integration, attrs)
    end
  end

  defp update_with_credentials(integration, attrs) do
    with {:ok, updated} = ok <- CalendarIntegrationQueries.update_credentials(integration, attrs) do
      UserRecovery.mark_user_recovered(:calendar, updated.id)
      ok
    end
  end

  # Callers supply the virtual field names (`:password`), never the encrypted
  # ones: those only exist after `encrypt_credentials/1` runs inside the
  # changeset, by which point the attrs have already been consumed.
  defp credentials_in_attrs?(attrs) when is_map(attrs) do
    fields = CalendarIntegrationSchema.credential_fields()

    Enum.any?(fields, fn f -> Map.has_key?(attrs, f) or Map.has_key?(attrs, Atom.to_string(f)) end)
  end
end
