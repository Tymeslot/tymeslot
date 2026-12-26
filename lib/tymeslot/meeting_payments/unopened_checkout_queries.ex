defmodule Tymeslot.MeetingPayments.UnopenedCheckoutQueries do
  @moduledoc """
  Bookings held for a payment nobody can make: their checkout never opened,
  or their payment failed without releasing them.
  """

  import Ecto.Query

  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  @typedoc "A one-to-one booking, or a series paid for at once, by its id."
  @type held :: {:meeting, Ecto.UUID.t()} | {:series, Ecto.UUID.t()}

  @doc """
  Up to `limit` one-to-one bookings and series awaiting payment, untouched
  since `cutoff`, whose payment is missing, failed, or pending with no
  checkout id; the longest held first.

  A pending payment with no checkout id whose checkout is known to have been
  finished all the same (`settling_since`) is left out: its money is on the
  way. Group meetings are left out too, as their seats are held by seat
  holds (`Tymeslot.Meetings.Workers.ExpireSeatHolds`).
  """
  @spec list_held_before(DateTime.t(), pos_integer()) :: [held()]
  def list_held_before(%DateTime{} = cutoff, limit) do
    query =
      from m in MeetingSchema,
        left_join: b in BookingPaymentSchema,
        on: (b.meeting_id == m.id and not b.seat_payment) or b.series_id == m.series_id,
        where: m.status == :awaiting_payment and m.capacity == 1 and m.updated_at <= ^cutoff,
        where:
          is_nil(b.id) or
            (b.inserted_at <= ^cutoff and
               (b.status == :failed or
                  (b.status == :pending and is_nil(b.provider_checkout_id) and
                     is_nil(b.settling_since)))),
        group_by: [m.series_id, coalesce(m.series_id, m.id)],
        order_by: min(m.updated_at),
        limit: ^limit,
        select: {m.series_id, type(coalesce(m.series_id, m.id), :binary_id)}

    query
    |> Repo.all()
    |> Enum.map(fn
      {nil, meeting_id} -> {:meeting, meeting_id}
      {series_id, _same} -> {:series, series_id}
    end)
  end
end
