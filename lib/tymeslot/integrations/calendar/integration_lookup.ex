defmodule Tymeslot.Integrations.Calendar.IntegrationLookup do
  @moduledoc """
  Loads a user's calendar integrations with their credentials decrypted.

  An integration whose credentials no longer decrypt (a changed key, a
  corrupt row) is flagged for reconnection as it is loaded, which also tells
  the owner. `Tymeslot.Integrations.Calendar.Management` delegates its reads
  here; the code below the context (the runtime, the providers, primary
  election) calls this module directly, so it never reaches up into the
  context to load what it works on.
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Shared.ReauthHandling

  @doc """
  Fetches a calendar integration by ID for a user, collapsing the
  `{:error, :requires_reencryption, integration}` arm into `{:error, :not_found}`
  after silently flagging the integration for reauthentication.

  Use this in non-Oban callers that only care about the two-outcome
  `{:ok, _} | {:error, :not_found}` shape. What the owner does to an
  integration uses `fetch_stored_integration_for_user/2`.
  """
  @spec fetch_integration_for_user(integer(), integer()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def fetch_integration_for_user(integration_id, user_id) do
    case CalendarIntegrationQueries.get_for_user(integration_id, user_id) do
      {:ok, integration} ->
        {:ok, integration}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :requires_reencryption, stale} ->
        flag_for_reauth(stale)
        {:error, :not_found}
    end
  end

  @doc """
  Fetches a calendar integration by ID for a user, whether or not its
  credentials still decrypt: one that cannot be read comes back as stored,
  with nil credentials.

  For what its owner does to it: reconnecting, disconnecting, asking whether
  it works, and changing the settings that are only Tymeslot's own. Anything
  that signs in to the provider with the stored credentials uses
  `fetch_integration_for_user/2`.
  """
  @spec fetch_stored_integration_for_user(integer(), integer()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  defdelegate fetch_stored_integration_for_user(integration_id, user_id),
    to: CalendarIntegrationQueries,
    as: :get_stored_for_user

  @doc """
  Lists the user's active calendar integrations whose credentials can be read,
  decrypted.

  An integration whose credentials no longer decrypt is left out and flagged
  for reconnection; see `partition_active_calendar_integrations/1`.
  """
  @spec list_active_calendar_integrations(integer()) :: [CalendarIntegrationSchema.t()]
  def list_active_calendar_integrations(user_id) do
    {readable, _unreadable} = partition_active_calendar_integrations(user_id)
    readable
  end

  @doc """
  Splits the user's active calendar integrations into those whose credentials
  can be read, decrypted, and those whose credentials no longer decrypt, as
  stored.

  Each unreadable integration not already awaiting reconnection is flagged for
  it. The caller decides what an unreadable one means: the availability check
  treats it as a calendar it could not read.
  """
  @spec partition_active_calendar_integrations(integer()) ::
          {[CalendarIntegrationSchema.t()], [CalendarIntegrationSchema.t()]}
  def partition_active_calendar_integrations(user_id) do
    user_id
    |> CalendarIntegrationQueries.list_active_for_user()
    |> decrypt_or_flag()
  end

  defp flag_for_reauth(integration), do: ReauthHandling.flag(:calendar, integration)

  # Only an integration not yet flagged is flagged here: these listings run on
  # every booking page load, and re-flagging reports the same undecryptable
  # row to error tracking each time.
  defp decrypt_or_flag(integrations) do
    {readable, unreadable} =
      Enum.split_with(
        integrations,
        &(CalendarIntegrationSchema.decryption_status(&1) == :ok)
      )

    unreadable
    |> Enum.reject(& &1.needs_reauth)
    |> Enum.each(&flag_for_reauth/1)

    {Enum.map(readable, &CalendarIntegrationSchema.decrypt_credentials/1), unreadable}
  end
end
