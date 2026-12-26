defmodule Tymeslot.MeetingPayments.EarlyReversalQueries do
  @moduledoc """
  Payments refunded or disputed at the provider before their completion was
  recorded, whose booking still waits for that completion.
  """

  import Ecto.Query

  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  @reversed_statuses [:disputed, :partially_refunded, :refunded]

  @doc """
  Up to `limit` payments taken on or before `cutoff` for a one-to-one booking
  or a series still awaiting payment, refunded or disputed with no completion
  recorded (`paid_at` nil), that have a checkout to ask the provider about;
  the oldest first.

  The booking has to be waiting still: a payment whose booking has moved on
  has nothing left to settle. Seat payments are left out, as their holds are
  swept on their own (`Tymeslot.Meetings.Workers.ExpireSeatHolds`).
  """
  @spec list_held_before(DateTime.t(), pos_integer()) :: [BookingPaymentSchema.t()]
  def list_held_before(%DateTime{} = cutoff, limit) do
    held =
      from m in MeetingSchema,
        where: m.status == :awaiting_payment,
        where:
          m.id == parent_as(:payment).meeting_id or
            m.series_id == parent_as(:payment).series_id

    query =
      from b in BookingPaymentSchema,
        as: :payment,
        where: b.status in ^@reversed_statuses and is_nil(b.paid_at),
        where: not b.seat_payment and not is_nil(b.provider_checkout_id),
        where: b.inserted_at <= ^cutoff and exists(held),
        order_by: [asc: b.inserted_at],
        limit: ^limit

    Repo.all(query)
  end
end
