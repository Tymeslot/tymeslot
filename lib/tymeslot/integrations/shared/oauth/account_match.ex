defmodule Tymeslot.Integrations.Shared.OAuth.AccountMatch do
  @moduledoc """
  Shared helpers for matching OAuth accounts to existing integrations
  and handling race conditions during creation.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema

  require Logger

  @doc """
  Runs `update_fn` when the account a reconnect signed in to may be written to
  the existing integration.

  A sign-in that names no account is always refused: nothing would say whether
  it is still the same account, and what was seen in the old one would be
  looked for in the new. An integration that has no account recorded takes the
  one the sign-in names.
  """
  @spec verify_account_match(
          map(),
          String.t() | nil,
          (-> result)
        ) :: result
        when result: {:ok, any()} | {:error, any()}
  def verify_account_match(existing, new_account_id, update_fn) do
    cond do
      is_nil(new_account_id) ->
        Logger.warning(
          "OAuth re-authorization refused: the sign-in named no account",
          integration_id: existing.id,
          existing_account_id: existing.provider_account_id
        )

        {:error,
         dgettext(
           "dashboard_integrations",
           "Could not verify your account identity. Please try again. If the problem persists, remove and re-add the integration."
         )}

      existing.provider_account_id in [nil, new_account_id] ->
        update_fn.()

      true ->
        Logger.warning("OAuth account mismatch during re-authorization",
          existing_account_id: existing.provider_account_id,
          new_account_id: new_account_id,
          integration_id: existing.id
        )

        {:error,
         dgettext(
           "dashboard_integrations",
           "You authenticated with a different account than the one linked to this integration. Please use the correct account."
         )}
    end
  end

  @doc """
  Creates a record with race condition protection against unique account constraint violations.

  If create fails with a unique account violation, retries by looking up the existing
  record and updating it instead. Any other refusal is returned as it is.
  """
  @spec create_with_race_protection(
          create_fn :: (-> {:ok, any()} | {:error, any()}),
          lookup_fn :: (-> {:ok, any()} | {:error, :not_found}),
          update_fn :: (any() -> {:ok, any()} | {:error, any()})
        ) :: {:ok, any()} | {:error, any()}
  def create_with_race_protection(create_fn, lookup_fn, update_fn) do
    case create_fn.() do
      {:ok, _record} = success ->
        success

      {:error, %Ecto.Changeset{} = cs} ->
        if unique_account_violation?(cs) do
          case lookup_fn.() do
            {:ok, existing} -> update_fn.(existing)
            {:error, :not_found} -> {:error, cs}
          end
        else
          {:error, cs}
        end

      {:error, _reason} = refused ->
        refused
    end
  end

  @doc """
  Finds an existing integration (active or inactive) by account, reactivating if needed,
  or creates a new one. Prevents duplicate rows when reconnecting an inactive account.

  - `find_any_fn` looks up any row (active or inactive) for the account
  - `update_fn` updates the found row's tokens and reactivates it
  - `create_fn` creates a new row if no match at all
  """
  @spec find_or_create_with_reactivation(
          find_any_fn :: (-> {:ok, any()} | {:error, :not_found}),
          update_fn :: (any() -> {:ok, any()} | {:error, any()}),
          create_fn :: (-> {:ok, any()} | {:error, any()})
        ) :: {:ok, any()} | {:error, any()}
  def find_or_create_with_reactivation(find_any_fn, update_fn, create_fn) do
    case find_any_fn.() do
      {:ok, existing} -> update_fn.(existing)
      {:error, :not_found} -> create_fn.()
    end
  end

  @doc """
  Checks whether a write was refused by the unique index on active video or
  calendar integrations' account keys.
  """
  @spec unique_account_violation?(Ecto.Changeset.t()) :: boolean()
  def unique_account_violation?(%Ecto.Changeset{errors: errors}) do
    account_indexes = [
      VideoIntegrationSchema.account_index(),
      CalendarIntegrationSchema.account_index()
    ]

    Enum.any?(errors, fn {_field, {_message, opts}} ->
      opts[:constraint] == :unique and opts[:constraint_name] in account_indexes
    end)
  end
end
