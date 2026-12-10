defmodule Tymeslot.Security.SendingBudget.ChargedRecipientQueries do
  @moduledoc """
  Data access for `sending_budget_recipients`: the hashed addresses each
  account has been charged to email.
  """
  import Ecto.Query

  alias Tymeslot.Clock
  alias Tymeslot.Repo
  alias Tymeslot.Security.SendingBudget.ChargedRecipientSchema

  @doc "Which of `hashes` are recorded for the account `user_id`."
  @spec recorded(pos_integer(), [binary()]) :: MapSet.t(binary())
  def recorded(_user_id, []), do: MapSet.new([])

  def recorded(user_id, hashes) do
    from(r in ChargedRecipientSchema,
      where: r.user_id == ^user_id and r.address_hash in ^hashes,
      select: r.address_hash
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "Records `hashes` for the account `user_id`; one already recorded stays as it was."
  @spec record(pos_integer(), [binary()]) :: :ok
  def record(_user_id, []), do: :ok

  def record(user_id, hashes) do
    now = DateTime.truncate(Clock.utc_now(), :second)
    rows = Enum.map(hashes, &%{user_id: user_id, address_hash: &1, inserted_at: now})

    Repo.insert_all(ChargedRecipientSchema, rows,
      on_conflict: :nothing,
      conflict_target: [:user_id, :address_hash]
    )

    :ok
  end
end
