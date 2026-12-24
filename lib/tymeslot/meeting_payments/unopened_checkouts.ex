defmodule Tymeslot.MeetingPayments.UnopenedCheckouts do
  @moduledoc """
  Releases one-to-one bookings and paid series held for a payment nobody can
  make.

  Such a booking is saved `awaiting_payment` before its checkout is opened,
  and released by whoever finds that the checkout could not be. A node that
  stops in between, or a release that fails, leaves it holding its slot, hidden
  from its host and blocking a change of their currency, with no checkout at
  the provider whose expiry would end it.

  Nobody is told: the booker was never sent to a checkout, or saw it fail. A
  checkout that opened although its answer was lost, and is paid after all,
  finds the booking expired and its payment failed, and brings it back or
  refunds it (`Webhooks.CheckoutCompleted`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.HeldMeetings
  alias Tymeslot.MeetingPayments.UnopenedCheckoutQueries
  alias Tymeslot.Repo

  @batch_limit 200

  @doc """
  Releases the bookings held since `cutoff` or longer
  (`UnopenedCheckoutQueries.list_held_before/2`), up to #{@batch_limit} at a
  time, and returns how each ended. `cutoff` must lie further back than a
  checkout can be paid, as one may have opened although its answer was lost.

  One that cannot be released is logged, and the rest go on.
  """
  @spec release_held_before(DateTime.t()) :: [:released | :skipped | :error]
  def release_held_before(%DateTime{} = cutoff) do
    cutoff
    |> UnopenedCheckoutQueries.list_held_before(@batch_limit)
    |> Enum.map(&release/1)
  end

  # Listed unlocked, so the payment is read and judged again under its lock,
  # which every path takes before the meeting's.
  defp release({kind, id} = held) do
    result =
      Repo.transaction(fn ->
        with :ok <- fail_unopened(payment_of(held)),
             {:ok, :expired, meeting} <- expire(held) do
          meeting
        else
          {:error, reason} -> Repo.rollback(reason)
          _settled_meanwhile -> nil
        end
      end)

    case result do
      {:ok, nil} ->
        :skipped

      {:ok, meeting} ->
        HeldMeetings.announce_expired(meeting)
        :released

      {:error, reason} ->
        Logger.error("Could not release a booking whose checkout never opened",
          held: kind,
          id: id,
          reason: LogFormat.reason(reason)
        )

        :error
    end
  end

  defp payment_of({:meeting, id}), do: BookingPaymentQueries.by_meeting_id(id)
  defp payment_of({:series, id}), do: BookingPaymentQueries.by_series_id(id)

  defp expire({:meeting, id}), do: HeldMeetings.expire(id)
  defp expire({:series, id}), do: HeldMeetings.expire_series(id)

  defp fail_unopened(nil), do: :ok

  defp fail_unopened(%BookingPaymentSchema{id: id}) do
    case BookingPaymentQueries.get_for_update(id) do
      {:ok, %{status: :failed}} ->
        :ok

      {:ok, %{status: :pending, provider_checkout_id: nil, settling_since: nil}} ->
        with {:ok, _cancelled} <-
               BookingPaymentQueries.cancel_if_pending(id, DateTime.utc_now(:second)),
             do: :ok

      _settled_or_opened ->
        :settled
    end
  end
end
