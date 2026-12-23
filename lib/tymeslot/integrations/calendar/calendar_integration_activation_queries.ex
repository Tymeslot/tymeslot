defmodule Tymeslot.Integrations.Calendar.CalendarIntegrationActivationQueries do
  @moduledoc """
  Pausing, switching off and reactivating calendar integrations, and the check
  that keeps a reactivated row clear of the `is_active`-predicated unique
  indexes.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @doc """
  Marks an active integration as paused by the system (see `SystemPause`),
  leaving it active. One its owner has switched off, or one marked already, is
  returned as it is.
  """
  @spec mark_paused_by_system(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Changeset.t()}
  def mark_paused_by_system(
        %CalendarIntegrationSchema{is_active: true, paused_by_system_at: nil} = integration
      ) do
    integration
    |> Changeset.change(paused_by_system_at: DateTime.truncate(Clock.utc_now(), :second))
    |> Repo.update()
  end

  def mark_paused_by_system(%CalendarIntegrationSchema{} = integration), do: {:ok, integration}

  @doc """
  Toggles the active status of an integration.

  When reactivating, checks that no other active integration exists for the same
  `(user_id, provider, provider_account_id)` to prevent a unique-constraint violation.
  """
  @spec toggle_active(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t() | :duplicate_account}
  def toggle_active(%CalendarIntegrationSchema{} = integration) do
    if integration.is_active do
      integration
      |> CalendarIntegrationSchema.activation_changeset(false)
      |> Repo.update()
    else
      case check_reactivation_conflict(integration) do
        :ok ->
          integration
          |> CalendarIntegrationSchema.activation_changeset(true)
          |> Repo.update()

        {:error, :duplicate_account} = err ->
          err
      end
    end
  end

  # Every uniqueness index here is predicated on `is_active = true`, so
  # reactivating a row moves it *into* the index. A row whose account id is
  # NULL falls under the legacy-row index on `(user_id, provider)`, and one
  # whose account id is the empty string falls under the account index, because
  # `''` is not NULL. Waving both through returned `:ok` for exactly the rows
  # that contend, with no concurrency involved at all.
  @spec check_reactivation_conflict(CalendarIntegrationSchema.t()) ::
          :ok | {:error, :duplicate_account}
  def check_reactivation_conflict(%{provider_account_id: nil} = integration) do
    if active_null_account_exists?(integration.user_id, integration.provider) do
      {:error, :duplicate_account}
    else
      :ok
    end
  end

  def check_reactivation_conflict(integration) do
    if active_account_exists?(
         integration.user_id,
         integration.provider,
         integration.provider_account_id
       ) do
      {:error, :duplicate_account}
    else
      :ok
    end
  end

  # Existence-only checks: the reactivation conflict check never needs the
  # conflicting row's credentials, and decrypting them (as the equivalent
  # `get_*` lookups do) can raise on a row whose ciphertext no longer decrypts
  # under the current keyring — turning a refusal into a crash.
  defp active_null_account_exists?(user_id, provider) do
    CalendarIntegrationSchema
    |> where(
      [c],
      c.user_id == ^user_id and c.provider == ^provider and
        is_nil(c.provider_account_id) and c.is_active == true
    )
    |> Repo.exists?()
  end

  defp active_account_exists?(user_id, provider, provider_account_id) do
    CalendarIntegrationSchema
    |> where(
      [c],
      c.user_id == ^user_id and
        c.provider == ^provider and
        c.provider_account_id == ^provider_account_id and
        c.is_active == true
    )
    |> Repo.exists?()
  end
end
