defmodule Tymeslot.MeetingPayments.SettlingPaymentQueries do
  @moduledoc """
  The `booking_payments` still settling: the attendee has finished the
  checkout and the money has yet to arrive, as a bank debit's does days
  later, or never.

  A payment is marked twice over at most. `settling_since` says since when
  Tymeslot has known it is settling. `refund_on_arrival_since` says the
  host's account left, or was frozen for deletion, while it was: its booking
  is released, the money is refunded in full should it arrive
  (`BookingPaymentSchema.refund_on_arrival?/1`), and the revocation of
  Tymeslot's access to the account waits for it
  (`Workers.DeauthorizeConnectAccount`). A payment that fails to settle
  loses both marks (`Webhooks.FailAndExpire`). One that arrives keeps them,
  as the record that its refund, while pending, still needs the access.
  """

  import Ecto.Query

  alias Ecto.UUID
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.ProviderKey
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.Repo

  @doc """
  Records that the provider reports `payment`'s checkout finished with its
  money still to arrive.

  A pending payment is marked settling. One failed already is left alone,
  as this news can be delivered after the payment settled either way, unless
  what failed it was no event of the provider's (`last_event_id` nil) and
  its account has left since: a disconnect that could not expire the
  checkout, which the attendee then finished. That one is to be refunded on
  arrival.
  """
  @spec record_settling(BookingPaymentSchema.t(), DateTime.t()) :: :ok
  def record_settling(%BookingPaymentSchema{id: id} = payment, now) do
    pending =
      from b in BookingPaymentSchema,
        where: b.id == ^id and b.status == :pending and is_nil(b.settling_since)

    case Repo.update_all(pending, set: [settling_since: now, updated_at: now]) do
      {1, _rows} -> :ok
      {0, _rows} -> record_settling_after_account_left(payment, now)
    end
  end

  defp record_settling_after_account_left(%{provider: provider} = payment, now) do
    live_account =
      from c in ConnectAccountSchema,
        where:
          c.provider == ^provider and c.provider_account_id == ^payment.provider_account_id and
            is_nil(c.deleted_at)

    left =
      from b in BookingPaymentSchema,
        where:
          b.id == ^payment.id and b.status == :failed and is_nil(b.paid_at) and
            is_nil(b.last_event_id) and is_nil(b.refund_on_arrival_since) and
            not exists(live_account)

    Repo.update_all(left,
      set: [settling_since: now, refund_on_arrival_since: now, updated_at: now]
    )

    :ok
  end

  @doc """
  Marks the payment `id`, whose booking the caller's transaction has just
  released, to be refunded on arrival when its money is still on its way:
  the provider said so just now (`settling?`), or an event has. Does nothing
  otherwise.
  """
  @spec mark_refund_on_arrival(UUID.t(), boolean(), DateTime.t()) :: :ok
  def mark_refund_on_arrival(id, settling?, now) when is_boolean(settling?) do
    query =
      from b in BookingPaymentSchema,
        where: b.id == ^id and (^settling? or not is_nil(b.settling_since)),
        update: [
          set: [
            settling_since: coalesce(b.settling_since, ^now),
            refund_on_arrival_since: ^now,
            updated_at: ^now
          ]
        ]

    Repo.update_all(query, [])
    :ok
  end

  @doc """
  Marks every payment of the host's known to be settling to be refunded on
  arrival, keeping the mark of one that has it.
  """
  @spec mark_refund_on_arrival_for_host(integer(), DateTime.t()) :: :ok
  def mark_refund_on_arrival_for_host(host_user_id, now) do
    query =
      from b in BookingPaymentSchema,
        where:
          b.host_user_id == ^host_user_id and b.status in [:pending, :failed] and
            is_nil(b.paid_at) and not is_nil(b.settling_since) and
            is_nil(b.refund_on_arrival_since)

    Repo.update_all(query, set: [refund_on_arrival_since: now, updated_at: now])
    :ok
  end

  @doc "How many of the host's pending payments are settling."
  @spec count_for_host(integer()) :: non_neg_integer()
  def count_for_host(host_user_id) do
    Repo.one(
      from b in BookingPaymentSchema,
        where:
          b.host_user_id == ^host_user_id and b.status == :pending and
            not is_nil(b.settling_since),
        select: count(b.id)
    )
  end

  @doc """
  The payments on the account `account_id` with `provider` that still need
  Tymeslot's access to it: to be refunded on arrival, and either not arrived
  or with a refund still pending. Oldest mark first.
  """
  @spec list_awaited(ProviderKey.t(), String.t()) :: [BookingPaymentSchema.t()]
  def list_awaited(provider, account_id) do
    awaited()
    |> where([b], b.provider == ^provider and b.provider_account_id == ^account_id)
    |> Repo.all()
  end

  @doc """
  Those of the payments `ids` still awaited, as `list_awaited/2` reads them,
  less any whose host's account has been deleted.
  """
  @spec list_awaited_by_ids([UUID.t()]) :: [BookingPaymentSchema.t()]
  def list_awaited_by_ids(ids) do
    awaited()
    |> where([b], b.id in ^ids and is_nil(b.host_deleted_at))
    |> Repo.all()
  end

  defp awaited do
    pending_refund =
      from r in RefundSchema,
        where: r.booking_payment_id == parent_as(:payment).id and r.status == :pending

    from b in BookingPaymentSchema,
      as: :payment,
      where: not is_nil(b.refund_on_arrival_since),
      where: is_nil(b.paid_at) or exists(pending_refund),
      order_by: [asc: b.refund_on_arrival_since, asc: b.id]
  end
end
