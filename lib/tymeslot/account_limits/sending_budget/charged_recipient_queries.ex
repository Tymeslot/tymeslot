defmodule Tymeslot.AccountLimits.SendingBudget.ChargedRecipientQueries do
  @moduledoc """
  Data access for `sending_budget_recipients`: the hashed addresses each
  account has been charged to email about each calendar event.
  """
  import Ecto.Query

  alias Tymeslot.AccountLimits.SendingBudget.ChargedRecipientSchema
  alias Tymeslot.Clock
  alias Tymeslot.Repo

  @doc """
  Which of `hashes` are recorded for the account `user_id` and the event
  `event_uid`; none for an event with no uid.
  """
  @spec recorded(pos_integer(), String.t() | nil, [binary()]) :: MapSet.t(binary())
  def recorded(user_id, event_uid, hashes) do
    case {ChargedRecipientSchema.event_hash(event_uid), hashes} do
      {nil, _hashes} ->
        MapSet.new()

      {_event_hash, []} ->
        MapSet.new()

      {event_hash, hashes} ->
        user_id |> recorded_query(event_hash, hashes) |> Repo.all() |> MapSet.new()
    end
  end

  defp recorded_query(user_id, event_hash, hashes) do
    from(r in ChargedRecipientSchema,
      where: r.user_id == ^user_id and r.event_hash == ^event_hash and r.address_hash in ^hashes,
      select: r.address_hash
    )
  end

  @doc """
  Records `hashes` for the account `user_id` and the event `event_uid`; one
  already recorded stays as it was, and nothing is recorded for an event
  with no uid.
  """
  @spec record(pos_integer(), String.t() | nil, [binary()]) :: :ok
  def record(user_id, event_uid, hashes) do
    case {ChargedRecipientSchema.event_hash(event_uid), hashes} do
      {nil, _hashes} -> :ok
      {_event_hash, []} -> :ok
      {event_hash, hashes} -> insert(user_id, event_hash, hashes)
    end
  end

  @doc "Deletes every record made before `cutoff`."
  @spec delete_recorded_before(DateTime.t()) :: {non_neg_integer(), nil}
  def delete_recorded_before(%DateTime{} = cutoff),
    do: Repo.delete_all(from(r in ChargedRecipientSchema, where: r.inserted_at < ^cutoff))

  defp insert(user_id, event_hash, hashes) do
    now = DateTime.truncate(Clock.utc_now(), :second)

    rows =
      Enum.map(
        hashes,
        &%{user_id: user_id, event_hash: event_hash, address_hash: &1, inserted_at: now}
      )

    Repo.insert_all(ChargedRecipientSchema, rows,
      on_conflict: :nothing,
      conflict_target: [:user_id, :event_hash, :address_hash]
    )

    :ok
  end

  @doc """
  The hashes of the events the owner of the calendar integration
  `integration_id` was charged for, for `carry_over/3`.
  """
  @spec event_hashes(pos_integer()) :: [binary()]
  def event_hashes(integration_id) do
    Repo.all(
      from(r in ChargedRecipientSchema,
        join: i in "calendar_integrations",
        on: i.user_id == r.user_id,
        where: i.id == ^integration_id,
        distinct: true,
        select: r.event_hash
      )
    )
  end

  @doc """
  Records what the owner of the calendar integration `integration_id` was
  charged for the event cached under `from_uid` for the same event under
  `to_uid` as well, when its calendar names it anew: the addresses a notice
  about it may reach stay the same.
  """
  @spec carry_over(pos_integer(), String.t(), String.t()) :: :ok
  def carry_over(integration_id, from_uid, to_uid) do
    case {ChargedRecipientSchema.event_hash(from_uid), ChargedRecipientSchema.event_hash(to_uid)} do
      {from_hash, to_hash} when is_binary(from_hash) and is_binary(to_hash) ->
        copy(integration_id, from_hash, to_hash)

      _no_uid ->
        :ok
    end
  end

  defp copy(integration_id, from_hash, to_hash) do
    rows =
      from(r in ChargedRecipientSchema,
        join: i in "calendar_integrations",
        on: i.user_id == r.user_id,
        where: i.id == ^integration_id and r.event_hash == ^from_hash,
        select: %{
          user_id: r.user_id,
          event_hash: type(^to_hash, :binary),
          address_hash: r.address_hash,
          inserted_at: r.inserted_at
        }
      )

    Repo.insert_all(ChargedRecipientSchema, rows,
      on_conflict: :nothing,
      conflict_target: [:user_id, :event_hash, :address_hash]
    )

    :ok
  end
end
