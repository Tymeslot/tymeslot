defmodule Tymeslot.MeetingPayments.PackageRefunds do
  @moduledoc """
  What a paid package's one payment owes its booker when the dates it paid
  for go.

  The payment is linked to the seat on the first date, but it paid for all of
  them, so it is never refunded, or reported, as that one seat's. What goes
  back is `Tymeslot.BookingSeries.Price.remaining_share_cents/3`: everything
  while every date is still to come, else the share of the dates that are.

  Deleting a package's meeting type cancels its dates one after the other,
  each in a transaction of its own. The first of them records one refund, for
  every date still to come, and the later ones find it recorded and add
  none, however far the deletion gets and however often it is tried again.
  """

  alias Tymeslot.BookingSeries.Price
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Clock
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.SeatPaymentQueries

  @typedoc "A booked package: its payment and series, and how many of its dates are still to come."
  @type booked :: %{
          payment: BookingPaymentSchema.t(),
          series: SeriesSchema.t(),
          to_come: non_neg_integer()
        }

  @typedoc "The part of a payment, in cents, that some of its dates stand for."
  @type share :: {BookingPaymentSchema.t(), pos_integer()}

  @doc """
  The paid packages with a live seat on any of the meetings `meeting_ids`,
  each once, oldest payment first, of those `host_user_id` was paid for. A
  date among `meeting_ids` counts as still to come even when it has just been
  cancelled.
  """
  @spec booked_on([binary()], integer(), DateTime.t()) :: [booked()]
  def booked_on(meeting_ids, host_user_id, now \\ Clock.utc_now()) do
    packages = SeatPaymentQueries.list_for_packages_on(meeting_ids, host_user_id)
    to_come = to_come(packages, meeting_ids, now)

    for {payment, series} <- packages,
        do: %{payment: payment, series: series, to_come: Map.get(to_come, series.id, 0)}
  end

  defp to_come([], _meeting_ids, _now), do: %{}

  defp to_come(packages, meeting_ids, now) do
    packages
    |> Enum.map(fn {_payment, series} -> series.id end)
    |> SeatPaymentQueries.count_package_dates_to_come(meeting_ids, now)
  end

  @doc """
  What withdrawing every date still to come gives back of each of `packages`,
  leaving out those with nothing to give back and those a dispute holds.
  """
  @spec withdrawal_shares([booked()]) :: [share()]
  def withdrawal_shares(packages), do: shares(packages, &share_cents(&1, &1.to_come))

  @doc """
  What the host is told of each of `packages` as one of its dates is
  withdrawn: the whole refund where that records it. Where the refund window
  has passed nothing is recorded and every date's own email says what the host
  is to refund by hand, so each is told what its date takes off the share still
  to come: together they name exactly what `withdrawal_shares/1` gave before the
  first date went.
  """
  @spec told_on_withdrawal([booked()]) :: [share()]
  def told_on_withdrawal(packages) do
    {refunded, by_hand} = Enum.split_with(packages, &Refunds.refundable?(&1.payment))
    withdrawal_shares(refunded) ++ shares(by_hand, &last_share_cents/1)
  end

  @doc "What one date of each of `packages` stands for, as `withdrawal_shares/1`."
  @spec date_shares([booked()]) :: [share()]
  def date_shares(packages), do: shares(packages, &share_cents(&1, 1))

  defp shares(packages, cents_of) do
    for %{payment: payment} = package <- packages,
        Refunds.refund_outstanding?(payment),
        cents = cents_of.(package),
        cents > 0,
        do: {payment, cents}
  end

  defp share_cents(%{payment: payment, series: series}, dates),
    do: Price.remaining_share_cents(series, payment, dates)

  # What one date fewer to come leaves off the package's share.
  defp last_share_cents(%{to_come: to_come} = package),
    do: share_cents(package, to_come) - share_cents(package, max(to_come - 1, 0))

  @doc """
  Records the refund that withdrawing the dates of `package` still to come
  owes, asked by `host_user_id`, sized under the payment's lock
  (`Refunds.request_remaining_refund_locked/4`). One the payment's dispute
  holds back is recorded for the dispute's close.
  """
  @spec request_withdrawal(booked(), integer()) ::
          {:ok, term()} | {:error, Refunds.refusal()}
  def request_withdrawal(%{payment: payment, series: series, to_come: to_come}, host_user_id) do
    Refunds.request_remaining_refund_locked(payment.id, host_user_id, :cancellation,
      at_most: &Price.remaining_share_cents(series, &1, to_come)
    )
  end

  @doc """
  Whether withdrawing its dates has recorded the refund of a package's
  `payment` already, whatever became of that refund.
  """
  @spec withdrawn?(map()) :: boolean()
  def withdrawn?(%{id: id}) when is_binary(id),
    do: RefundQueries.recorded_from?(id, :cancellation)

  def withdrawn?(_payment), do: false

  @doc """
  What the close of its dispute leaves to refund of the seat payment
  `payment`, whose cancellation refund is recorded: no limit (`nil`) for a
  single seat, which was to be refunded whole, and for a package the share
  recorded, less what was given back since and what the dispute took.

  Every refund recorded with the share or after it counts, whoever made it: a
  host whose share refund failed may have refunded by hand, in Tymeslot or in
  the provider's dashboard. One recorded before does not, since the share was
  sized with it taken off what was left to refund. What counts is when
  Tymeslot learnt of it, not when the provider made it.
  """
  @spec owed_after_dispute_cents(BookingPaymentSchema.t()) :: non_neg_integer() | nil
  def owed_after_dispute_cents(%BookingPaymentSchema{} = payment) do
    if SeatPaymentQueries.for_package?(payment) do
      refunds = RefundQueries.list_for_payment(payment.id)
      shares = Enum.filter(refunds, &(&1.source == :cancellation))
      given_back = Enum.filter(refunds, &given_back_since?(&1, shares))

      max(total_cents(shares) - total_cents(given_back) - payment.disputed_lost_cents, 0)
    end
  end

  # Times are kept to the second. A refund of the same second counts, since
  # giving the same money back twice cannot be undone.
  defp given_back_since?(%RefundSchema{status: :failed}, _shares), do: false
  defp given_back_since?(_refund, []), do: false

  defp given_back_since?(refund, [first_share | _rest]),
    do: DateTime.compare(refund.inserted_at, first_share.inserted_at) != :lt

  @spec total_cents([RefundSchema.t()]) :: non_neg_integer()
  defp total_cents(refunds), do: Enum.reduce(refunds, 0, &(&1.amount_cents + &2))
end
