defmodule Tymeslot.MeetingPayments.BookingPaymentQueriesTest do
  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :payments

  alias Ecto.UUID
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.SeatPaymentQueries

  # Releasing one package after another in any other order than a changed
  # date releases them would have the two wait on each other.
  test "lock_pending_for_host lists single seats, then each package by its series" do
    host = insert(:user)
    meeting = insert(:group_meeting, organizer_user_id: host.id)
    [low, high] = Enum.sort([UUID.generate(), UUID.generate()])

    payments =
      for {key, series_id} <- [high: high, low: low, single: nil], into: %{} do
        if series_id, do: insert(:booking_series, id: series_id, organizer_user: host)

        hold =
          insert(:seat_hold,
            meeting: meeting,
            series_id: series_id,
            series_position: series_id && 1
          )

        payment =
          insert(:booking_payment,
            meeting: meeting,
            seat_hold_id: hold.id,
            seat_payment: true,
            status: :pending,
            host_user_id: host.id,
            provider_checkout_id: "cs_#{key}"
          )

        {key, payment.id}
      end

    assert Enum.map(BookingPaymentQueries.lock_pending_for_host(host.id), & &1.id) ==
             [payments.single, payments.low, payments.high]
  end

  test "count_pending_for_host counts the checkouts that can still be paid" do
    host = insert(:user)

    open =
      insert(:booking_payment,
        meeting: insert(:meeting),
        host_user_id: host.id,
        provider_checkout_id: "cs_counted"
      )

    # No checkout was opened for it, so there is none to cancel.
    insert(:booking_payment, meeting: insert(:meeting), host_user_id: host.id)

    settling =
      insert(:booking_payment,
        meeting: insert(:meeting),
        host_user_id: host.id,
        provider_checkout_id: "cs_finished",
        settling_since: DateTime.utc_now(:second)
      )

    listed = BookingPaymentQueries.list_pending_for_host(host.id)
    assert Enum.sort(Enum.map(listed, & &1.id)) == Enum.sort([open.id, settling.id])

    assert BookingPaymentQueries.count_pending_for_host(host.id) == 1
  end

  describe "a group meeting's seat payments" do
    test "by_meeting_id ignores seat payments" do
      host = insert(:user)
      meeting = insert(:group_meeting, organizer_user_id: host.id)
      [first_hold, second_hold] = insert_pair(:seat_hold, meeting: meeting)

      first =
        insert(:booking_payment,
          meeting: meeting,
          seat_hold_id: first_hold.id,
          participant: insert(:participant, meeting: meeting),
          seat_payment: true,
          host_user_id: host.id,
          inserted_at: ~U[2026-11-01 10:00:00Z]
        )

      second =
        insert(:booking_payment,
          meeting: meeting,
          seat_hold_id: second_hold.id,
          participant: insert(:participant, meeting: meeting),
          seat_payment: true,
          host_user_id: host.id,
          inserted_at: ~U[2026-11-01 10:05:00Z]
        )

      assert BookingPaymentQueries.by_meeting_id(meeting.id) == nil
      assert BookingPaymentQueries.for_meeting(meeting.id) == nil
      assert BookingPaymentQueries.for_meeting_for_host(meeting.id, host.id) == nil

      assert Enum.map(SeatPaymentQueries.list_for_live_seats(meeting.id), & &1.id) ==
               [first.id, second.id]
    end

    test "list_for_live_seats leaves out a payment that never became a seat and a seat left" do
      meeting = insert(:group_meeting)
      [refused_hold, left_hold, live_hold] = insert_list(3, :seat_hold, meeting: meeting)
      left = insert(:participant, meeting: meeting, cancelled_at: ~U[2026-11-01 09:00:00Z])

      insert(:booking_payment,
        meeting: meeting,
        seat_hold_id: refused_hold.id,
        seat_payment: true
      )

      insert(:booking_payment,
        meeting: meeting,
        seat_hold_id: left_hold.id,
        participant: left,
        seat_payment: true
      )

      live =
        insert(:booking_payment,
          meeting: meeting,
          seat_hold_id: live_hold.id,
          participant: insert(:participant, meeting: meeting),
          seat_payment: true
        )

      assert Enum.map(SeatPaymentQueries.list_for_live_seats(meeting.id), & &1.id) == [
               live.id
             ]
    end

    test "list_for_live_seats leaves out a one-to-one booking's payment" do
      meeting = insert(:meeting)
      payment = insert(:booking_payment, meeting: meeting)

      assert SeatPaymentQueries.list_for_live_seats(meeting.id) == []
      assert BookingPaymentQueries.by_meeting_id(meeting.id).id == payment.id
    end
  end

  describe "by_seat_hold_id/1" do
    test "finds the payment opened for a hold" do
      meeting = insert(:group_meeting)
      hold = insert(:seat_hold, meeting: meeting)

      payment =
        insert(:booking_payment, meeting: meeting, seat_hold_id: hold.id, seat_payment: true)

      assert SeatPaymentQueries.by_seat_hold_id(hold.id).id == payment.id
    end

    test "is nil for an unknown or malformed id" do
      assert SeatPaymentQueries.by_seat_hold_id(UUID.generate()) == nil
      assert SeatPaymentQueries.by_seat_hold_id("not-a-uuid") == nil
    end
  end
end
