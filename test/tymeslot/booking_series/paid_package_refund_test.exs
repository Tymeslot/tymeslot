defmodule Tymeslot.BookingSeries.PaidPackageRefundTest do
  @moduledoc """
  What a booked package's one payment gives back when its dates go: the
  whole while every date is to come, else the share of those that are, and
  only once whichever way they go; nothing when its booker cancels, nor when
  a date's event is deleted from the host's calendar. The payment is linked
  to the seat on the first date, and nothing that reads it takes it for that
  one date's.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PaidPackageTestHelpers
  import Tymeslot.PaidSeriesTestHelpers, only: [account: 0, stub_charge_backfill: 0]

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.CalendarMock
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.Provider.Refund
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.ChargeDisputeClosed
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.Refunds
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Meetings.MeetingListQueries
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  # 10_001 over four dates, rounded down.
  @whole 10_001
  @three_dates 7_500
  @one_date 2_500

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    stub_charge_backfill()

    ctx = paid_package()
    lead = hold_package!(ctx.type)
    :ok = pay_package(lead)
    assert [%{amount_cents: @whole} = payment] = host_payments(ctx)

    Map.merge(ctx, %{series: Repo.get!(SeriesSchema, lead.series_id), payment: payment})
  end

  # The first date is over: it began three days ago.
  defp first_date_held(ctx) do
    starts_at = DateTime.add(DateTime.utc_now(:second), -3, :day)

    ctx.dates
    |> hd()
    |> Changeset.change(start_time: starts_at, end_time: DateTime.add(starts_at, 1, :hour))
    |> Repo.update!()
  end

  # Bob books the same dates, on a Checkout Session of his own.
  defp bob_books(ctx) do
    ctx.payment
    |> Changeset.change(
      provider_checkout_id: "cs_ADA_#{ctx.payment.id}",
      provider_payment_id: "pi_ADA_#{ctx.payment.id}",
      provider_charge_id: "ch_ADA_#{ctx.payment.id}"
    )
    |> Repo.update!()

    bob = %{"name" => "Bob", "email" => "bob@example.com"}
    :ok = ctx.type |> hold_package!(bob) |> pay_package("evt_BOB_PAID")
    [bobs] = Enum.reject(host_payments(ctx), &(&1.id == ctx.payment.id))
    bobs
  end

  defp cancel(ctx, caller, opts \\ []) do
    BookingSeries.cancel_remaining(
      ctx.series,
      [caller: caller, acting_user: ctx.host.user] ++ opts
    )
  end

  defp disputed(ctx) do
    ctx.payment
    |> Changeset.change(status: :disputed, provider_charge_id: charge_id(ctx))
    |> Repo.update!()
  end

  defp charge_id(ctx), do: "ch_#{ctx.payment.id}"

  defp dispute_closes(ctx, status, amount \\ @whole) do
    ChargeDisputeClosed.handle(%{
      "id" => "evt_DISPUTE_#{System.unique_integer([:positive])}",
      "account" => account(),
      "type" => "charge.dispute.closed",
      "created" => System.os_time(:second),
      "data" => %{
        "object" => %{
          "id" => "dp_#{ctx.payment.id}",
          "object" => "dispute",
          "charge" => charge_id(ctx),
          "amount" => amount,
          "status" => status
        }
      }
    })
  end

  # The type went an hour ago, and Stripe declined the refund of the dates
  # still to come.
  defp share_refund_fails(ctx) do
    {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)

    [share] =
      ctx.payment.id
      |> RefundQueries.list_for_payment()
      |> Enum.filter(&(&1.source == :cancellation))

    assert share.amount_cents == @three_dates
    share |> recorded_earlier(1) |> fails()
  end

  defp fails(refund), do: refund |> Changeset.change(status: :failed) |> Repo.update!()

  defp recorded_earlier(refund, hours) do
    refund
    |> Changeset.change(inserted_at: DateTime.add(refund.inserted_at, -hours, :hour))
    |> Repo.update!()
  end

  defp requested_by_host(ctx, cents) do
    {:ok, refund} =
      Refunds.request_refund(ctx.payment, cents, :host, host_user_id: ctx.host.user.id)

    refund
  end

  defp refunded_by_host(ctx, cents) do
    {:ok, settled, :settled} =
      ctx |> requested_by_host(cents) |> Refunds.settle_succeeded(made(cents))

    settled
  end

  defp refunded_in_dashboard(ctx, cents) do
    :ok = Refunds.reconcile(Repo.reload!(ctx.payment), [made(cents)])

    assert [%{amount_cents: ^cents}] =
             ctx.payment.id
             |> RefundQueries.list_for_payment()
             |> Enum.filter(&(&1.source == :external))
  end

  defp made(cents) do
    %Refund{
      id: "re_#{System.unique_integer([:positive])}",
      state: :committed,
      amount_cents: cents,
      charge_refunded_cents: cents,
      created_at: DateTime.utc_now(:second)
    }
  end

  defp given_back_on_dispute(ctx),
    do: for({:late_payment, cents} <- refunds_of(ctx.payment), do: cents)

  defp refund_jobs, do: length(all_enqueued(worker: ExecuteRefund))

  # What each cancelled date's email tells the host of its money, by date.
  defp told(ctx) do
    jobs = all_enqueued(worker: EmailWorker, args: %{action: "send_cancellation_emails"})
    by_meeting = Map.new(jobs, &{&1.args["meeting_id"], &1.args["seat_refund"]})
    Enum.map(ctx.dates, &by_meeting[&1.id])
  end

  defp paid_too_long_ago(ctx) do
    ctx.payment
    |> Repo.reload!()
    |> Changeset.change(paid_at: DateTime.add(DateTime.utc_now(:second), -61, :day))
    |> Repo.update!()
  end

  # What the emails leave to the host to refund, by date, of those that do.
  defp to_refund_by_hand(ctx) do
    for %{"outside_window" => %{"totals" => [total]}} <- told(ctx), do: total["amount_cents"]
  end

  defp outstanding(ctx),
    do:
      ctx.host.user.id |> BookingPayments.list_outstanding_refunds_for_host() |> Enum.map(& &1.id)

  describe "the host cancelling a booker's package" do
    test "refunds all of it while every date is to come", ctx do
      assert {:ok, %{refund: {:scheduled, @whole}}} = cancel(ctx, :organizer)
      assert refunds_of(ctx.payment) == [{:series_host, @whole}]
      assert refund_jobs() == 1
    end

    test "refunds three quarters once one of the four was held", ctx do
      first_date_held(ctx)

      assert {:ok, %{refund: {:scheduled, @three_dates}, cancelled: three}} =
               cancel(ctx, :organizer)

      assert length(three) == 3
      assert refunds_of(ctx.payment) == [{:series_host, @three_dates}]
      assert outstanding(ctx) == []
    end
  end

  test "its booker cancelling it is refunded nothing", ctx do
    assert {:ok, %{refund: :none, cancelled: cancelled}} = cancel(ctx, :attendee)
    assert length(cancelled) == 4
    assert refunds_of(ctx.payment) == []
  end

  describe "deleting the type" do
    test "refunds each package once, whole, while every date is to come", ctx do
      bobs = bob_books(ctx)

      assert MeetingTypes.upcoming_seat_refunds(ctx.type) ==
               %{count: 2, totals: [%{currency: "eur", amount_cents: 2 * @whole}]}

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)

      assert refunds_of(ctx.payment) == [{:cancellation, @whole}]
      assert refunds_of(bobs) == [{:cancellation, @whole}]
      assert refund_jobs() == 2
    end

    test "refunds the share of the dates to come once one was held", ctx do
      first_date_held(ctx)

      assert %{count: 1, totals: [%{amount_cents: @three_dates}]} =
               MeetingTypes.upcoming_seat_refunds(ctx.type)

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert refunds_of(ctx.payment) == [{:cancellation, @three_dates}]
      assert outstanding(ctx) == []
    end

    test "tells the host of the refund with the first date to go, and only then", ctx do
      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)

      assert [%{"choice" => "full", "count" => 1, "totals" => [total]} | later] = told(ctx)
      assert total["amount_cents"] == @whole
      assert later == [nil, nil, nil]
    end

    test "refunds nothing more when taken up again after stopping halfway", ctx do
      [first, second | _rest] = ctx.dates

      for date <- [first, second],
          do: {:ok, _cancelled} = PlannedSessions.cancel(date, ctx.host.user.id, withdraw: true)

      assert refunds_of(ctx.payment) == [{:cancellation, @whole}]
      assert %{count: 0, totals: []} = MeetingTypes.upcoming_seat_refunds(ctx.type)

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert refunds_of(ctx.payment) == [{:cancellation, @whole}]
    end

    # A refund Stripe declined gives its money back to the balance, so only
    # the record that it was asked for keeps a later date from asking again.
    test "asks for no second refund after the first one failed", ctx do
      [_held, second | _rest] = ctx.dates
      first_date_held(ctx)
      {:ok, _cancelled} = PlannedSessions.cancel(second, ctx.host.user.id, withdraw: true)

      [refund] = RefundQueries.list_for_payment(ctx.payment.id)
      refund |> Changeset.change(status: :failed) |> Repo.update!()

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert refunds_of(ctx.payment) == [{:cancellation, @three_dates}]
    end

    test "leaves the host's own cancellation after it nothing to refund", ctx do
      [_held, second | _rest] = ctx.dates
      first_date_held(ctx)
      {:ok, _cancelled} = PlannedSessions.cancel(second, ctx.host.user.id, withdraw: true)

      assert {:ok, %{refund: :none}} = cancel(ctx, :organizer)
      assert refunds_of(ctx.payment) == [{:cancellation, @three_dates}]
    end

    test "gives nothing back to a booker who had left", ctx do
      {:ok, _cancelled} = cancel(ctx, :attendee)

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert refunds_of(ctx.payment) == []
    end

    # Nothing is recorded, so the emails are all the host has to go by: they
    # add up to what is left to refund, the odd cent included.
    test "past the refund window leaves the whole price to the host, split over the emails",
         ctx do
      paid_too_long_ago(ctx)

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert refunds_of(ctx.payment) == []
      assert to_refund_by_hand(ctx) == [2_501, 2_500, 2_500, 2_500]
    end

    test "past the refund window leaves out what the host refunded before", ctx do
      refunded_by_host(ctx, 6_000)
      paid_too_long_ago(ctx)

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)

      told = to_refund_by_hand(ctx)
      assert told == [1_501, 2_500]
      assert Enum.sum(told) == @whole - 6_000
    end

    test "past the refund window leaves the share of the dates to come once one was held", ctx do
      first_date_held(ctx)
      paid_too_long_ago(ctx)

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert Enum.sum(to_refund_by_hand(ctx)) == @three_dates
    end
  end

  describe "a dispute" do
    setup ctx do
      first_date_held(ctx)
      disputed(ctx)
      {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      :ok
    end

    test "open at the deletion holds the share back until it is won", ctx do
      assert [%{source: :cancellation, status: :failed, amount_cents: @three_dates}] =
               RefundQueries.list_for_payment(ctx.payment.id)

      assert refund_jobs() == 0

      assert :ok = dispute_closes(ctx, "won")

      assert Enum.sort(refunds_of(ctx.payment)) ==
               [{:cancellation, @three_dates}, {:late_payment, @three_dates}]

      assert refund_jobs() == 1

      assert :ok = dispute_closes(ctx, "won")
      assert refund_jobs() == 1
    end

    test "that took part of the money leaves the rest of the share", ctx do
      assert :ok = dispute_closes(ctx, "lost", 4_000)

      assert Enum.sort(refunds_of(ctx.payment)) ==
               [{:cancellation, @three_dates}, {:late_payment, @three_dates - 4_000}]
    end

    test "lost whole leaves nothing to refund", ctx do
      assert :ok = dispute_closes(ctx, "lost")
      assert refunds_of(ctx.payment) == [{:cancellation, @three_dates}]
    end
  end

  test "a dispute won after the share was refunded gives back nothing more", ctx do
    first_date_held(ctx)
    {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
    disputed(ctx)

    assert :ok = dispute_closes(ctx, "won")
    assert refunds_of(ctx.payment) == [{:cancellation, @three_dates}]
  end

  describe "a dispute won after the share's refund failed" do
    setup ctx do
      first_date_held(ctx)
      :ok
    end

    test "leaves out what the host refunded by hand since", ctx do
      share_refund_fails(ctx)
      refunded_by_host(ctx, 3_000)
      disputed(ctx)

      assert :ok = dispute_closes(ctx, "won")
      assert given_back_on_dispute(ctx) == [@three_dates - 3_000]
    end

    test "leaves out what was refunded in the provider's dashboard since", ctx do
      share_refund_fails(ctx)
      refunded_in_dashboard(ctx, 3_000)
      disputed(ctx)

      assert :ok = dispute_closes(ctx, "won")
      assert given_back_on_dispute(ctx) == [@three_dates - 3_000]
    end

    test "gives back nothing once the host refunded the whole share", ctx do
      share_refund_fails(ctx)
      refunded_by_host(ctx, @three_dates)
      disputed(ctx)

      assert :ok = dispute_closes(ctx, "won")
      assert given_back_on_dispute(ctx) == []
    end

    test "still counts a host's refund that failed in its turn as owed", ctx do
      share_refund_fails(ctx)
      ctx |> requested_by_host(3_000) |> fails()
      disputed(ctx)

      assert :ok = dispute_closes(ctx, "won")
      assert given_back_on_dispute(ctx) == [@three_dates]
    end

    # The share was sized knowing of it: the dates to come are owed on top.
    test "gives back the whole share beside a refund made before the dates went", ctx do
      ctx |> refunded_by_host(1_000) |> recorded_earlier(2)
      share_refund_fails(ctx)
      disputed(ctx)

      assert :ok = dispute_closes(ctx, "won")
      assert given_back_on_dispute(ctx) == [@three_dates]
    end
  end

  test "a dispute won on a package still booked gives back nothing", ctx do
    disputed(ctx)

    assert :ok = dispute_closes(ctx, "won")
    assert refunds_of(ctx.payment) == []
  end

  describe "a date whose calendar event the host deleted" do
    test "refunds nothing, and the host is told that date's share", ctx do
      [first, second | _rest] = ctx.dates
      assert {:ok, _cancelled} = Cancel.execute_external(first)
      assert {:ok, _cancelled} = Cancel.execute_external(second)

      assert refunds_of(ctx.payment) == []

      assert [
               %{"choice" => "none", "count" => 1, "totals" => [%{"amount_cents" => @one_date}]},
               %{"choice" => "none", "count" => 1, "totals" => [%{"amount_cents" => @one_date}]},
               nil,
               nil
             ] = told(ctx)
    end

    test "says so of a disputed payment instead", ctx do
      disputed(ctx)
      assert {:ok, _cancelled} = ctx.dates |> Enum.at(1) |> Cancel.execute_external()

      assert [nil, %{"count" => 0, "disputed" => 1}, nil, nil] = told(ctx)
    end

    test "owes the booker a refund only once no date is left", ctx do
      [first | rest] = ctx.dates
      {:ok, _cancelled} = Cancel.execute_external(first)
      assert outstanding(ctx) == []

      for date <- rest, do: {:ok, _cancelled} = Cancel.execute_external(date)
      assert outstanding(ctx) == [ctx.payment.id]
    end

    test "leaves the others their share when the type goes", ctx do
      {:ok, _cancelled} = ctx.dates |> hd() |> Cancel.execute_external()

      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.type)
      assert refunds_of(ctx.payment) == [{:cancellation, @three_dates}]
    end
  end

  describe "reading the payment" do
    test "an email about one date does not carry the whole package's price", ctx do
      [lead_seat | _rest] = package_seats(ctx.series.id)
      date = hd(ctx.dates)

      assert %{id: id} = BookingPayments.payment_for_participant(lead_seat.id)
      assert id == ctx.payment.id

      recipient = Recipient.from_participant(lead_seat)
      assert AppointmentBuilder.from_meeting(date, recipient, nil)[:booking_payment] == nil
    end

    test "every date's card shows the booker's one payment", ctx do
      bobs = bob_books(ctx)

      cards =
        MeetingListQueries.list_meetings_for_organizer_paginated_cursor(ctx.host.user.id, [])

      assert length(cards) == 4

      for card <- cards do
        assert Map.new(card.participants, &{&1.email, &1.booking_payment.id}) ==
                 %{"ada@example.com" => ctx.payment.id, "bob@example.com" => bobs.id}
      end
    end
  end
end
