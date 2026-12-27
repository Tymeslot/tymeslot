defmodule Tymeslot.Telegram.TelegramQueries do
  @moduledoc """
  Database queries for Telegram integrations and deliveries.

  Shared CRUD operations across notification providers live in
  `Tymeslot.Notifications.IntegrationQueries`; this module owns Telegram-
  specific query logic (link-token lookup, status derivation post-processing,
  delivery stats) and delegates the rest.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Notifications.IntegrationQueries
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token
  alias Tymeslot.Telegram.{TelegramDeliverySchema, TelegramIntegrationSchema}

  # ============================================================================
  # Integration Queries
  # ============================================================================

  @stub_ttl_minutes 30

  @doc """
  Returns the user's integrations, newest first, with their status derived.

  Expired setup stubs are filtered out rather than deleted: a listing is a
  pure read, and the rows are reclaimed later by the scheduled cleanup in
  `cleanup_orphaned_stubs/0`.
  """
  @spec list_integrations(integer()) :: [TelegramIntegrationSchema.t()]
  def list_integrations(user_id) do
    TelegramIntegrationSchema
    |> IntegrationQueries.for_user(user_id)
    |> where(^excluding_expired_stubs())
    |> Repo.all()
    |> Enum.map(&TelegramIntegrationSchema.derive_status/1)
  end

  @doc """
  Deletes every never-linked setup stub the user owns, whatever its age.
  Integrations that were linked and later disconnected are kept.
  """
  @spec delete_pending_stubs(integer()) :: {non_neg_integer(), nil | [term()]}
  def delete_pending_stubs(user_id) do
    TelegramIntegrationSchema
    |> where([i], i.user_id == ^user_id)
    |> where(^never_linked())
    |> Repo.delete_all()
  end

  @doc """
  Deletes the given setup stub if it is still one: it belongs to `user_id`
  and has never been linked. A stub the bot linked in the meantime is kept.
  """
  @spec delete_pending_stub(integer(), integer()) :: {non_neg_integer(), nil | [term()]}
  def delete_pending_stub(id, user_id) do
    TelegramIntegrationSchema
    |> where([i], i.id == ^id and i.user_id == ^user_id)
    |> where(^never_linked())
    |> Repo.delete_all()
  end

  @doc """
  Deletes every user's abandoned setup stubs: never linked, created more than
  #{@stub_ttl_minutes} minutes ago, and not holding a link token issued within
  that window.

  Runs on a schedule from `Tymeslot.Workers.DataRetentionWorker`, never from a
  read path. `list_integrations/1` hides expired stubs on its own, so the
  cadence of this job only governs when the rows are reclaimed.
  """
  @spec cleanup_orphaned_stubs() :: {non_neg_integer(), nil | [term()]}
  def cleanup_orphaned_stubs do
    TelegramIntegrationSchema
    |> where(^expired_stub(stub_cutoff()))
    |> Repo.delete_all()
  end

  @spec list_active_integrations_for_event(integer(), String.t()) :: [
          TelegramIntegrationSchema.t()
        ]
  def list_active_integrations_for_event(user_id, event_type) do
    TelegramIntegrationSchema
    |> IntegrationQueries.list_active_for_event(user_id, event_type)
    |> Enum.filter(&TelegramIntegrationSchema.should_be_active?/1)
  end

  @doc """
  Finds the unlinked integration holding `token`, provided the token was
  issued after `issued_after`.
  """
  @spec find_by_link_token(String.t(), DateTime.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found}
  def find_by_link_token(token, issued_after) do
    token_hash = Token.hash_token(token)

    result =
      TelegramIntegrationSchema
      |> where([i], i.link_token_hash == ^token_hash and is_nil(i.chat_id))
      |> where([i], i.link_token_issued_at > ^issued_after)
      |> Repo.one()

    case result do
      nil -> {:error, :not_found}
      integration -> {:ok, TelegramIntegrationSchema.derive_status(integration)}
    end
  end

  @spec get_integration(integer(), integer()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found}
  def get_integration(id, user_id) do
    TelegramIntegrationSchema
    |> IntegrationQueries.get_for_user(id, user_id)
    |> maybe_derive_status()
  end

  @spec get_integration(integer()) :: {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found}
  def get_integration(id) do
    TelegramIntegrationSchema
    |> IntegrationQueries.get(id)
    |> maybe_derive_status()
  end

  @spec create_integration(map()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def create_integration(attrs) do
    attrs
    |> TelegramIntegrationSchema.create_changeset()
    |> IntegrationQueries.insert()
    |> maybe_derive_status()
  end

  @doc """
  Creates a shared-bot setup stub holding `link_token`, the one-time token of
  the deep link that will link its chat.
  """
  @spec create_link_stub(map(), String.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def create_link_stub(attrs, link_token) do
    attrs
    |> TelegramIntegrationSchema.create_changeset()
    |> TelegramIntegrationSchema.link_changeset(%{link_token: link_token})
    |> IntegrationQueries.insert()
    |> maybe_derive_status()
  end

  @spec update_integration(TelegramIntegrationSchema.t(), map()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_integration(%TelegramIntegrationSchema{} = integration, attrs) do
    integration
    |> TelegramIntegrationSchema.user_changeset(attrs)
    |> IntegrationQueries.update()
    |> maybe_derive_status()
  end

  @doc """
  Updates the link state (`chat_id`, `link_token`) of an integration that may
  have been deleted since it was loaded, returning `{:error, :not_found}`
  rather than raising in that case.
  """
  @spec update_link_state(TelegramIntegrationSchema.t(), map()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_link_state(%TelegramIntegrationSchema{} = integration, attrs) do
    changeset = TelegramIntegrationSchema.link_changeset(integration, attrs)

    case Repo.update(changeset, stale_error_field: :id) do
      {:error, %Ecto.Changeset{errors: [{:id, {_message, [stale: true]}} | _rest]}} ->
        {:error, :not_found}

      result ->
        maybe_derive_status(result)
    end
  end

  @spec delete_integration(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def delete_integration(%TelegramIntegrationSchema{} = integration),
    do: IntegrationQueries.delete(integration)

  @spec set_active(TelegramIntegrationSchema.t(), boolean()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def set_active(%TelegramIntegrationSchema{} = integration, active?) do
    TelegramIntegrationSchema
    |> IntegrationQueries.set_active(integration, active?)
    |> maybe_derive_status()
  end

  @doc "See `IntegrationQueries.auto_disable/3`."
  @spec auto_disable(TelegramIntegrationSchema.t(), String.t()) ::
          {:ok, TelegramIntegrationSchema.t(), TelegramIntegrationSchema.t() | nil}
          | {:error, :not_found | Ecto.Changeset.t()}
  def auto_disable(%TelegramIntegrationSchema{id: id}, reason) do
    with {:ok, disabled, previous} <-
           IntegrationQueries.auto_disable(TelegramIntegrationSchema, id, reason),
         do: {:ok, TelegramIntegrationSchema.derive_status(disabled), previous}
  end

  @spec record_success(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def record_success(%TelegramIntegrationSchema{} = integration) do
    TelegramIntegrationSchema
    |> IntegrationQueries.record_success(integration)
    |> maybe_derive_status()
  end

  @spec increment_failure(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found}
  def increment_failure(%TelegramIntegrationSchema{id: id}) do
    TelegramIntegrationSchema
    |> IntegrationQueries.increment_failure(id)
    |> maybe_derive_status()
  end

  @spec enable_integration(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def enable_integration(%TelegramIntegrationSchema{} = integration) do
    TelegramIntegrationSchema
    |> IntegrationQueries.enable(integration)
    |> maybe_derive_status()
  end

  # ============================================================================
  # Delivery Queries
  # ============================================================================

  @spec list_deliveries(integer(), keyword()) :: [TelegramDeliverySchema.t()]
  def list_deliveries(integration_id, opts),
    do:
      IntegrationQueries.list_deliveries(
        TelegramDeliverySchema,
        :integration_id,
        integration_id,
        opts
      )

  @spec create_delivery(map()) :: {:ok, TelegramDeliverySchema.t()} | {:error, Ecto.Changeset.t()}
  def create_delivery(attrs),
    do: IntegrationQueries.create_delivery(TelegramDeliverySchema, attrs)

  @spec get_delivery_stats(integer(), keyword()) :: map()
  def get_delivery_stats(integration_id, opts \\ []) do
    IntegrationQueries.delivery_stats(
      TelegramDeliverySchema,
      :integration_id,
      integration_id,
      Keyword.get(opts, :days, 7)
    )
  end

  @doc "Deletes Telegram delivery log rows older than `days`; see `IntegrationQueries.cleanup_old_deliveries/2`."
  @spec cleanup_old_deliveries(integer()) :: {non_neg_integer(), nil}
  def cleanup_old_deliveries(days),
    do: IntegrationQueries.cleanup_old_deliveries(TelegramDeliverySchema, days)

  defp excluding_expired_stubs, do: dynamic(not (^expired_stub(stub_cutoff())))

  defp stub_cutoff, do: DateTime.add(DateTime.utc_now(), -@stub_ttl_minutes * 60, :second)

  # A setup stub the user never completed: no chat was ever linked to it. An
  # integration that was linked and later lost its chat is not a stub.
  defp never_linked, do: dynamic([i], is_nil(i.chat_id) and is_nil(i.linked_at))

  # A stub whose setup window has passed: never linked, created before the
  # cutoff, and without a link token issued since. Deleting and hiding share
  # this one definition so the two can never drift apart.
  defp expired_stub(cutoff) do
    dynamic(
      [i],
      ^never_linked() and i.inserted_at < ^cutoff and
        (is_nil(i.link_token_issued_at) or i.link_token_issued_at < ^cutoff)
    )
  end

  defp maybe_derive_status({:ok, integration}),
    do: {:ok, TelegramIntegrationSchema.derive_status(integration)}

  defp maybe_derive_status(error), do: error
end
