defmodule Tymeslot.AccountLimits.SendingBudget.RefusedBookingQueries do
  @moduledoc """
  Data access for `sending_budget_refused_bookings`: the bookings each
  account's sending budget refused, one row per account.
  """
  import Ecto.Query

  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookingSchema
  alias Tymeslot.Repo

  @doc "Counts one more refused booking for the account `user_id`, refused at `now`."
  @spec record(pos_integer(), DateTime.t()) :: :ok
  def record(user_id, %DateTime{} = now) do
    now = DateTime.truncate(now, :second)

    Repo.insert_all(
      RefusedBookingSchema,
      [
        %{
          user_id: user_id,
          refused_count: 1,
          last_refused_at: now,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: [inc: [refused_count: 1], set: [last_refused_at: now, updated_at: now]],
      conflict_target: [:user_id]
    )

    :ok
  end

  @doc """
  Claims the email about the account's refused bookings: true, stamped at
  `now`, when none was claimed after `cutoff`. Run in the transaction that
  inserts the email's job.
  """
  @spec claim_notice(pos_integer(), DateTime.t(), DateTime.t()) :: boolean()
  def claim_notice(user_id, %DateTime{} = cutoff, %DateTime{} = now) do
    unclaimed =
      from(r in RefusedBookingSchema,
        where: r.user_id == ^user_id and (is_nil(r.notified_at) or r.notified_at <= ^cutoff)
      )

    {count, _rows} =
      Repo.update_all(unclaimed, set: [notified_at: DateTime.truncate(now, :second)])

    count == 1
  end

  @doc """
  The account's refused bookings not dismissed, the latest refused after
  `since`; nil when there are none.
  """
  @spec undismissed(pos_integer(), DateTime.t()) :: RefusedBookingSchema.t() | nil
  def undismissed(user_id, %DateTime{} = since) do
    Repo.one(
      from(r in RefusedBookingSchema,
        where: r.user_id == ^user_id and r.refused_count > 0 and r.last_refused_at > ^since
      )
    )
  end

  @doc "Sets the account's count of refused bookings back to none."
  @spec dismiss(pos_integer()) :: :ok
  def dismiss(user_id) do
    rows = from(r in RefusedBookingSchema, where: r.user_id == ^user_id)
    Repo.update_all(rows, set: [refused_count: 0])
    :ok
  end
end
