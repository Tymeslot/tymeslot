defmodule Tymeslot.MeetingPayments.SeatHoldCheckouts do
  @moduledoc """
  What becomes of a seat hold's checkout when the hold ends without being
  paid for: its open checkout expired once the hold is released for a
  cancelled meeting or a moved planned session, and its pending payment failed when the checkout could
  never be opened. Opening and abandoning a checkout is
  `Tymeslot.MeetingPayments.CheckoutSessions`.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.CheckoutSessions
  alias Tymeslot.MeetingPayments.SeatPaymentQueries
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema

  @doc """
  After the transaction that released `holds` for a cancelled meeting or a
  moved planned session has committed: expires each hold's open checkout (`CheckoutSessions.abandon_seat_checkout/1`)
  and tells its booker's payment page it expired. Best effort: a checkout
  the provider completes anyway is refunded in full, its hold having been
  released for good (`Tymeslot.Meetings.SeatHoldConversion`), so a failure to expire one is logged
  and the rest go on.
  """
  @spec abandon_released_seat_holds([SeatHoldSchema.t()]) :: :ok
  def abandon_released_seat_holds(holds) when is_list(holds) do
    Enum.each(holds, fn hold ->
      case CheckoutSessions.abandon_seat_checkout(hold.id) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Could not expire the checkout of a released seat hold",
            seat_hold_id: hold.id,
            reason: LogFormat.reason(reason)
          )
      end

      SeatHolds.broadcast(hold.id, :expired)
    end)
  end

  @doc """
  Fails the payment opened for the seat hold `hold_id` if it is still
  pending, locking it first. Must run inside the transaction releasing the
  hold, before the meeting and the hold are locked (payment, meeting, hold
  is the order every path takes).

  `CheckoutSessions` fails the payment itself when its checkout cannot be
  opened, so this is for one still `pending` as its hold is released: that
  write did not happen, or the checkout's outcome never arrived. Returns
  `{:ok, :unchanged}` when there is no pending payment for the hold.
  """
  @spec fail_seat_payment(String.t()) ::
          {:ok, BookingPaymentSchema.t() | :unchanged} | {:error, Ecto.Changeset.t()}
  def fail_seat_payment(hold_id) do
    case SeatPaymentQueries.lock_by_seat_hold_id(hold_id) do
      %BookingPaymentSchema{status: :pending} = payment ->
        BookingPaymentQueries.update(payment, %{status: :failed})

      _settled_or_missing ->
        {:ok, :unchanged}
    end
  end
end
