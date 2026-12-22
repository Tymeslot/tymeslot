defmodule Tymeslot.BookingSeries.Price do
  @moduledoc """
  What the sessions of a series cost, for every place that turns a price and
  a session count into an amount.

  A recurring or flexible series is priced per session: the type's price, or
  the `unit_price_cents` a booked series snapshotted from it, for each. A
  package has one price for all its dates together, whatever their number,
  held in the same two fields.
  """

  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.PackageRefunds

  @doc """
  What `count` sessions cost in all, in cents, on a meeting type or a booked
  series: the price for each, or a package's one price. Nil when nothing is
  charged.
  """
  @spec total_cents(SeriesSchema.t() | map(), pos_integer()) :: pos_integer() | nil
  def total_cents(%SeriesSchema{mode: mode, unit_price_cents: cents}, count),
    do: total(mode, cents, count)

  def total_cents(%{payment_required: true, price_cents: cents} = meeting_type, count),
    do: total(Map.get(meeting_type, :series_mode), cents, count)

  def total_cents(_free, _count), do: nil

  defp total(mode, cents, count)
       when is_integer(cents) and cents > 0 and is_integer(count) and count > 0,
       do: if(mode == :package, do: cents, else: cents * count)

  defp total(_mode, _cents, _count), do: nil

  @doc """
  The share of a paid `series` that `remaining` of its sessions stand for,
  which a host cancelling them refunds by default; never more than `payment`
  has left to refund.

  One session's price for each. For a package, everything left to refund
  while all its dates are still to come, else the price divided over its
  dates (`occurrences_count`) times those remaining, rounded down; and
  nothing once the host has withdrawn its dates, which refunded them all
  (`Tymeslot.MeetingPayments.PackageRefunds`).
  """
  @spec remaining_share_cents(SeriesSchema.t(), map(), non_neg_integer()) :: non_neg_integer()
  def remaining_share_cents(%SeriesSchema{unit_price_cents: price} = series, payment, remaining)
      when is_integer(price) and is_integer(remaining) and remaining > 0 do
    refundable = MeetingPayments.refundable_remaining_cents(payment)

    case series do
      %{mode: :package} ->
        if PackageRefunds.withdrawn?(payment),
          do: 0,
          else: package_share(series, remaining, refundable)

      _priced_per_session ->
        min(price * remaining, refundable)
    end
  end

  def remaining_share_cents(%SeriesSchema{}, _payment, _remaining), do: 0

  defp package_share(%{occurrences_count: count}, remaining, refundable) when remaining >= count,
    do: refundable

  defp package_share(series, remaining, refundable),
    do: min(div(series.unit_price_cents * remaining, series.occurrences_count), refundable)
end
