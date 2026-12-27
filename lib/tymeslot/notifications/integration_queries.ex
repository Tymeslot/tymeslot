defmodule Tymeslot.Notifications.IntegrationQueries do
  @moduledoc """
  Shared data-access boundary for notification provider integrations
  (Slack, Telegram, future providers).

  Outbound user notifications across multiple providers share common business
  concepts: a per-user collection of integrations, subscriptions to event
  types, active/paused state, a failure counter that gates auto-disabling,
  and per-delivery success/failure tracking. Their database rows therefore
  share the same CRUD shape — only the schema module and a handful of
  provider-specific quirks differ.

  This module exposes those shared CRUD and aggregate shapes parameterised
  by the schema module, so each provider's queries module can delegate the
  genuinely identical parts here and keep its own quirks local. It is **not**
  a generic technical layer: it is the data-access boundary for the
  Notifications domain, which Slack, Telegram and webhooks implement.

  The delivery-log functions also take the delivery row's foreign key,
  `:integration_id` for the chat channels and `:webhook_id` for webhooks.

  Provider-specific quirks (e.g. `SlackQueries.delete_pending_stubs/1`'s
  OAuth-pending-stub cleanup, `TelegramQueries.find_by_link_token/2`'s
  link-token + chat-id lookup, Telegram's `derive_status/1` post-processing)
  stay in the per-provider query module.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.BatchDeleteQueries
  alias Tymeslot.Repo

  @doc """
  Query selecting every integration row owned by `user_id`, newest first.
  Providers compose their own filters onto it; `list_for_user/2` runs it as is.
  """
  @spec for_user(module(), integer()) :: Ecto.Query.t()
  def for_user(schema, user_id) do
    schema
    |> where([i], i.user_id == ^user_id)
    |> order_by([i], desc: i.inserted_at)
  end

  @doc """
  Returns all integration rows owned by `user_id`, newest first.
  """
  @spec list_for_user(module(), integer()) :: [Ecto.Schema.t()]
  def list_for_user(schema, user_id) do
    schema
    |> for_user(user_id)
    |> Repo.all()
  end

  @doc """
  Looks up an integration by primary key.
  """
  @spec get(module(), integer()) :: {:ok, Ecto.Schema.t()} | {:error, :not_found}
  def get(schema, id) do
    case Repo.get(schema, id) do
      nil -> {:error, :not_found}
      integration -> {:ok, integration}
    end
  end

  @doc """
  Looks up an integration by primary key, scoped to `user_id`.
  """
  @spec get_for_user(module(), integer(), integer()) ::
          {:ok, Ecto.Schema.t()} | {:error, :not_found}
  def get_for_user(schema, id, user_id) do
    case Repo.get_by(schema, id: id, user_id: user_id) do
      nil -> {:error, :not_found}
      integration -> {:ok, integration}
    end
  end

  @doc """
  Inserts the given changeset.
  """
  @spec insert(Ecto.Changeset.t()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def insert(changeset), do: Repo.insert(changeset)

  @doc """
  Updates the given changeset.
  """
  @spec update(Ecto.Changeset.t()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def update(changeset), do: Repo.update(changeset)

  @doc """
  Deletes the given integration row.
  """
  @spec delete(Ecto.Schema.t()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def delete(integration), do: Repo.delete(integration)

  @doc """
  Counts one more failure in a row for the integration with the given primary
  key, atomically, and returns the updated row. The first failure of the run
  dates it in `failing_since`. `set` names further columns to write with it.
  """
  @spec increment_failure(module(), integer(), keyword()) ::
          {:ok, Ecto.Schema.t()} | {:error, :not_found}
  def increment_failure(schema, id, set \\ []) do
    now = DateTime.truncate(Clock.utc_now(), :second)

    query =
      from i in schema,
        where: i.id == ^id,
        select: i,
        update: [
          inc: [failure_count: 1],
          set: [failing_since: coalesce(i.failing_since, type(^now, :utc_datetime))]
        ]

    case Repo.update_all(query, set: set) do
      {0, _rows} ->
        {:error, :not_found}

      {_count, [updated]} ->
        {:ok, updated}
    end
  end

  @doc """
  Sets the integration's `is_active` flag via `schema.state_transition_changeset/2`.
  Switching it on ends its run of failures: nothing was sent while it was off,
  so those before say nothing of the days since.
  """
  @spec set_active(module(), Ecto.Schema.t(), boolean()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def set_active(schema, integration, active?) do
    integration
    |> schema.state_transition_changeset(active_attrs(active?))
    |> Repo.update()
  end

  defp active_attrs(true), do: %{is_active: true, failure_count: 0, failing_since: nil}
  defp active_attrs(false), do: %{is_active: false}

  @doc """
  Stamps the integration as successfully fired right now and ends its run of
  failures. Applied via `schema.state_transition_changeset/2`.
  """
  @spec record_success(module(), Ecto.Schema.t()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def record_success(schema, integration) do
    integration
    |> schema.state_transition_changeset(%{
      last_triggered_at: DateTime.utc_now(),
      failure_count: 0,
      failing_since: nil
    })
    |> Repo.update()
  end

  @doc """
  Re-enables an auto-disabled integration: clears `disabled_at` /
  `disabled_reason`, ends its run of failures, and sets `is_active` to true.
  Applied via `schema.state_transition_changeset/2`.
  """
  @spec enable(module(), Ecto.Schema.t()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def enable(schema, integration) do
    integration
    |> schema.state_transition_changeset(%{
      is_active: true,
      disabled_at: nil,
      disabled_reason: nil,
      failure_count: 0,
      failing_since: nil
    })
    |> Repo.update()
  end

  @doc """
  Switches an integration off for `reason` on the system's behalf, returning
  it as it now is and as it was before, or `nil` in place of the latter when it
  was auto-disabled already: deliveries failing together each ask for this, and
  only the first writes. Applied via `schema.state_transition_changeset/2`.
  """
  @spec auto_disable(module(), integer(), String.t()) ::
          {:ok, updated :: Ecto.Schema.t(), previous :: Ecto.Schema.t() | nil}
          | {:error, :not_found | Ecto.Changeset.t()}
  def auto_disable(schema, id, reason) do
    transaction =
      Repo.transaction(fn ->
        case Repo.one(from(i in schema, where: i.id == ^id, lock: "FOR UPDATE")) do
          nil -> Repo.rollback(:not_found)
          %{is_active: false, disabled_at: %DateTime{}} = disabled -> {disabled, nil}
          integration -> {write_auto_disabled(schema, integration, reason), integration}
        end
      end)

    with {:ok, {updated, previous}} <- transaction, do: {:ok, updated, previous}
  end

  defp write_auto_disabled(schema, integration, reason) do
    changes = %{is_active: false, disabled_at: DateTime.utc_now(), disabled_reason: reason}

    case integration |> schema.state_transition_changeset(changes) |> Repo.update() do
      {:ok, updated} -> updated
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc """
  Returns integrations for `user_id` that are eligible to fire for
  `event_type`: subscribed to the event, currently active, and not
  auto-disabled.

  Provider-specific eligibility filters (e.g. OAuth-pending Slack rows that
  have no `channel_id`, or Telegram rows with no `chat_id`) are intentionally
  not applied here — each provider's queries module layers its own filter on
  top of this result.
  """
  @spec list_active_for_event(module(), integer(), String.t()) :: [Ecto.Schema.t()]
  def list_active_for_event(schema, user_id, event_type) do
    schema
    |> where([i], i.user_id == ^user_id)
    |> where([i], i.is_active == true)
    |> where([i], is_nil(i.disabled_at))
    |> where([i], fragment("? = ANY(?)", ^event_type, i.events))
    |> Repo.all()
  end

  # ============================================================================
  # Delivery logs
  # ============================================================================

  @doc """
  Lists the delivery rows of one integration, newest first. Options:
  `:limit` (default 50) and `:offset` (default 0).
  """
  @spec list_deliveries(module(), atom(), integer(), keyword()) :: [Ecto.Schema.t()]
  def list_deliveries(delivery_schema, foreign_key, integration_id, opts) do
    delivery_schema
    |> where([d], field(d, ^foreign_key) == ^integration_id)
    |> order_by([d], desc: d.inserted_at)
    |> limit(^Keyword.get(opts, :limit, 50))
    |> offset(^Keyword.get(opts, :offset, 0))
    |> Repo.all()
  end

  @doc "Inserts a delivery row through `delivery_schema.changeset/2`."
  @spec create_delivery(module(), map()) :: {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def create_delivery(delivery_schema, attrs) do
    delivery_schema
    |> struct()
    |> delivery_schema.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Deletes delivery rows older than `days`, in bounded batches (see
  `BatchDeleteQueries`) so a large backlog cannot outlast the database
  timeout in one transaction. One row is written per attempt, so these
  tables grow without bound unless pruned. A zero, negative or non-integer
  retention is a no-op, so a misconfigured value can never wipe a table.
  """
  @spec cleanup_old_deliveries(module(), integer()) :: {non_neg_integer(), nil}
  def cleanup_old_deliveries(delivery_schema, days) when is_integer(days) and days > 0 do
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)
    BatchDeleteQueries.delete_older_than(delivery_schema, :inserted_at, cutoff)
  end

  def cleanup_old_deliveries(_delivery_schema, _days), do: {0, nil}

  @doc """
  Computes delivery success/failure statistics for an integration's delivery
  rows over the last `days_ago` days, in one query. The `delivery_schema` is
  the provider-specific delivery schema module (e.g. `SlackDeliverySchema`),
  and `foreign_key` the column naming the integration.

  All notification provider deliveries share the same outcome shape — a
  `response_status` and an `error_message` — so this aggregate is provider-
  agnostic.

  Returns a map with `:total`, `:successful`, `:failed`, `:success_rate`
  (rounded to one decimal place), and `:period_days`.
  """
  @spec delivery_stats(module(), atom(), integer(), pos_integer()) :: %{
          total: non_neg_integer(),
          successful: non_neg_integer(),
          failed: non_neg_integer(),
          success_rate: float(),
          period_days: pos_integer()
        }
  def delivery_stats(delivery_schema, foreign_key, integration_id, days_ago) do
    since = DateTime.add(DateTime.utc_now(), -days_ago, :day)

    %{total: total, successful: successful, failed: failed} =
      Repo.one(
        from d in delivery_schema,
          where: field(d, ^foreign_key) == ^integration_id and d.inserted_at >= ^since,
          select: %{
            total: count(d.id),
            successful: filter(count(d.id), d.response_status >= 200 and d.response_status < 300),
            failed: filter(count(d.id), d.response_status >= 400 or not is_nil(d.error_message))
          }
      )

    %{
      total: total,
      successful: successful,
      failed: failed,
      success_rate: if(total > 0, do: Float.round(successful / total * 100, 1), else: 0.0),
      period_days: days_ago
    }
  end
end
