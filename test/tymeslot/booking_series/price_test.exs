defmodule Tymeslot.BookingSeries.PriceTest do
  @moduledoc """
  A series is priced per session, a package once for all its dates, and so
  is the share a host refunds for the sessions still to come.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :payments
  @moduletag :bookings

  import Tymeslot.Factory

  alias Ecto.UUID
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Emails.SeriesBuilder
  alias Tymeslot.MeetingPayments

  defp series(mode, unit \\ 1_000),
    do: %SeriesSchema{mode: mode, unit_price_cents: unit, occurrences_count: 3}

  defp paid(amount, attrs \\ []),
    do: build(:paid_booking_payment, [amount_cents: amount] ++ attrs)

  describe "total_cents/2" do
    test "is each session's price, or a package's one price" do
      type = %{payment_required: true, price_cents: 1_000, series_mode: :recurring}

      assert BookingSeries.total_cents(type, 3) == 3_000
      assert BookingSeries.total_cents(%{type | series_mode: :package}, 3) == 1_000
      assert BookingSeries.total_cents(series(:flexible), 3) == 3_000
      assert BookingSeries.total_cents(series(:package), 3) == 1_000
    end

    test "is nil when nothing is charged" do
      type = %{payment_required: false, price_cents: 1_000, series_mode: :package}

      assert BookingSeries.total_cents(type, 3) == nil
      assert BookingSeries.total_cents(series(:package, nil), 3) == nil
    end
  end

  describe "remaining_share_cents/3" do
    test "of a package is all of it, its remaining dates' part, or nothing" do
      package = series(:package)

      assert BookingSeries.remaining_share_cents(package, paid(1_000), 3) == 1_000
      assert BookingSeries.remaining_share_cents(package, paid(1_000), 2) == 666
      assert BookingSeries.remaining_share_cents(package, paid(1_000), 1) == 333
      assert BookingSeries.remaining_share_cents(package, paid(1_000), 0) == 0
    end

    test "of a package is never more than is left to refund" do
      package = series(:package)
      partly = paid(1_000, refunded_amount_cents: 500)

      assert BookingSeries.remaining_share_cents(package, partly, 3) == 500
      assert BookingSeries.remaining_share_cents(package, partly, 2) == 500
      assert BookingSeries.remaining_share_cents(package, partly, 1) == 333
    end

    test "of any other series is each remaining session's price, up to what is left" do
      flexible = series(:flexible)

      assert BookingSeries.remaining_share_cents(flexible, paid(3_000), 2) == 2_000

      assert BookingSeries.remaining_share_cents(
               flexible,
               paid(3_000, refunded_amount_cents: 2_500),
               2
             ) == 500
    end
  end

  test "cancelling one booking of a series payment refunds one session's share" do
    for {mode, share} <- [package: 333, flexible: 1_000] do
      payment = paid(3_000, series_id: UUID.generate(), series: series(mode))
      assert MeetingPayments.default_cancellation_refund_cents(payment) == share
    end
  end

  test "an email shows a package's one price as the total paid" do
    host = insert(:user)
    insert(:profile, user: host)

    for {mode, cents} <- [package: 1_000, flexible: 2_000] do
      series =
        insert(:booking_series,
          organizer_user: host,
          mode: mode,
          frequency: nil,
          interval: nil,
          unit_price_cents: 1_000
        )

      seats =
        for position <- 1..2 do
          meeting = insert(:group_meeting)
          insert(:participant, meeting: meeting, series_id: series.id, series_position: position)
        end

      assert SeriesBuilder.build(series, seats, currency: "eur").total ==
               %{cents: cents, currency: "eur"}
    end
  end
end
