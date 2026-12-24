defmodule Tymeslot.MeetingPayments.Webhooks.PaymentAfterStartTest do
  @moduledoc """
  A payment that arrives once what it pays for has started: a bank debit
  settling days after its checkout, for one meeting, a series, a held group
  seat or a held package, still waiting or expired meanwhile. Nothing is
  booked and all of the money goes back.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration
  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]
  import Mox, only: [stub: 3]
  import Tymeslot.Factory
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]
  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]

  alias Ecto.Changeset
  alias Tymeslot.CalendarMock
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.PaidPackageTestHelpers, as: PaidPackage
  alias Tymeslot.PaidSeriesTestHelpers, as: PaidSeries
  alias Tymeslot.Repo
  alias Tymeslot.SeatCheckoutTestHelpers, as: Seats
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded
  alias Tymeslot.Workers.SeriesAnnouncementWorker

  setup :enable_meeting_payments

  setup do
    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    stub(CalendarMock, :get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    :ok
  end

  describe "a single booking" do
    setup do
      %{id: unique} = user = insert(:user)
      meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

      payment =
        insert(:booking_payment,
          meeting: meeting,
          host_user_id: user.id,
          provider_account_id: "acct_LATE_#{unique}",
          provider_checkout_id: "cs_LATE_#{unique}"
        )

      StripeStub.stub(
        :retrieve_payment_intent,
        StripeStubResponses.payment_intent("pi_LATE", "ch_LATE_#{unique}")
      )

      %{meeting: meeting, payment: payment}
    end

    test "paid by bank debit is refunded in full when the debit settles after the meeting",
         %{meeting: meeting, payment: payment} do
      :ok = Phoenix.PubSub.subscribe(Tymeslot.PubSub, Checkout.payment_topic(meeting.id))

      assert :ok = CheckoutSessionCompleted.handle(paid_event("evt_OPEN", payment, "unpaid"))
      assert Repo.reload!(meeting).status == :awaiting_payment

      freeze_clock(DateTime.add(meeting.start_time, 6, :day))
      settled = paid_event("evt_SETTLED", payment)
      assert :ok = CheckoutSessionCompleted.handle(settled)

      assert Repo.reload!(meeting).status == :expired
      assert Repo.reload!(payment).status == :paid
      assert [%{source: :late_payment, amount_cents: refunded}] = refunds(payment)
      assert refunded == payment.amount_cents
      assert_received :expired
      refute_enqueued(worker: CalendarEventWorker)
      refute_enqueued(worker: EmailWorker)

      # The reconciler reporting the same checkout refunds nothing twice.
      assert :ok = CheckoutSessionCompleted.handle(%{settled | "id" => "reconcile:cs_LATE"})
      assert [_one] = refunds(payment)

      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_LATE"))
      assert %{success: 1} = Oban.drain_queue(queue: :payments, with_scheduled: true)
      assert Repo.reload!(payment).status == :refunded
      assert [_email] = all_enqueued(worker: SendBookingPaymentRefunded)
    end

    test "that expired is not brought back, though its slot is free",
         %{meeting: meeting, payment: payment} do
      set_status(meeting, :expired)
      set_status(payment, :failed)
      freeze_clock(DateTime.add(meeting.start_time, 6, :minute))

      assert :ok = CheckoutSessionCompleted.handle(paid_event("evt_RECOVER", payment))

      assert Repo.reload!(meeting).status == :expired
      assert Repo.reload!(payment).status == :paid
      assert [%{source: :late_payment, amount_cents: refunded}] = refunds(payment)
      assert refunded == payment.amount_cents
      refute_enqueued(worker: CalendarEventWorker)
    end

    test "is confirmed by a payment reported moments after the start",
         %{meeting: meeting, payment: payment} do
      freeze_clock(DateTime.add(meeting.start_time, 4, :minute))

      assert :ok = CheckoutSessionCompleted.handle(paid_event("evt_PROMPT", payment))

      assert Repo.reload!(meeting).status == :confirmed
      assert refunds(payment) == []
    end

    test "awaiting approval is refunded rather than put to the host",
         %{meeting: meeting, payment: payment} do
      meeting
      |> Changeset.change(approval_requested_at: DateTime.utc_now(:second))
      |> Repo.update!()

      freeze_clock(DateTime.add(meeting.start_time, 1, :day))

      assert :ok = CheckoutSessionCompleted.handle(paid_event("evt_GATED", payment))

      assert Repo.reload!(meeting).status == :expired
      assert [%{source: :late_payment}] = refunds(payment)
      refute_enqueued(worker: EmailWorker)
    end
  end

  describe "a series" do
    setup do
      PaidSeries.stub_charge_backfill()
      host = PaidSeries.paid_host()
      PaidSeries.expect_checkout()

      assert {:ok, :payment_required, %{series: series}} =
               PaidSeries.book(host, PaidSeries.paid_series_type(host), 3)

      %{series: series, payment: BookingPayments.payment_for_series(series.id)}
    end

    test "whose first session has started is refused whole, later sessions included",
         %{series: series, payment: payment} do
      freeze_clock(DateTime.add(PaidSeries.at(7), 1, :hour))

      assert :ok = CheckoutSessionCompleted.handle(series_paid(series))

      assert_series_refused(series, payment)
    end

    test "that expired is not brought back once its first session has started",
         %{series: series, payment: payment} do
      expired = PaidSeries.expired_event("evt_EXPIRED", series.id)
      assert :ok = CheckoutSessionExpired.handle(expired)
      assert Repo.reload!(payment).status == :failed

      freeze_clock(DateTime.add(PaidSeries.at(7), 1, :hour))
      assert :ok = CheckoutSessionCompleted.handle(series_paid(series))

      assert_series_refused(series, payment)
    end
  end

  describe "a held group seat" do
    setup {Seats, :seat_host}

    test "is refunded, and released, once its session has started", ctx do
      meeting = Seats.slot(ctx, status: :confirmed)
      insert(:participant, meeting: meeting, email: "seated@example.com")
      {hold, payment} = Seats.held_seat(ctx, meeting, email: "late@example.com", seats: 2)
      :ok = Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(hold.id))
      freeze_clock(DateTime.add(ctx.start_time, 6, :minute))

      assert :ok = CheckoutSessionCompleted.handle(Seats.completed_event("evt_SEAT", payment))

      assert_seat_refunded(payment)
      assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
      assert_received :expired

      # The session goes on for whoever is on it.
      assert Repo.reload!(meeting).status == :confirmed

      assert [%{email: "seated@example.com"}] =
               ParticipantQueries.list_live_for_meeting(meeting.id)
    end

    test "that lapsed is refunded once its session has started", ctx do
      meeting = Seats.slot(ctx, status: :confirmed)
      insert(:participant, meeting: meeting, email: "seated@example.com")
      {_hold, payment} = Seats.lapsed_seat(ctx, meeting, "late@example.com")
      freeze_clock(DateTime.add(ctx.start_time, 6, :minute))

      assert :ok = CheckoutSessionCompleted.handle(Seats.completed_event("evt_LAPSED", payment))

      assert_seat_refunded(payment)

      assert [%{email: "seated@example.com"}] =
               ParticipantQueries.list_live_for_meeting(meeting.id)
    end

    test "is booked by a payment reported moments after the start", ctx do
      meeting = Seats.slot(ctx)
      {_hold, payment} = Seats.held_seat(ctx, meeting, email: "prompt@example.com")
      freeze_clock(DateTime.add(ctx.start_time, 4, :minute))

      assert :ok = CheckoutSessionCompleted.handle(Seats.completed_event("evt_PROMPT", payment))

      assert [%{email: "prompt@example.com"}] =
               ParticipantQueries.list_live_for_meeting(meeting.id)

      assert Seats.refunds_for(payment) == []
    end
  end

  describe "a held package" do
    test "whose first date has started is refused whole, later dates included" do
      %{type: type} = ctx = PaidPackage.paid_package()
      lead = PaidPackage.hold_package!(type)
      [payment] = PaidPackage.host_payments(ctx)
      late = DateTime.add(hd(PaidPackage.package_starts()), 6, :minute)
      freeze_clock(%{late | microsecond: {0, 6}})

      assert :ok = PaidPackage.pay_package(lead)

      assert PaidPackage.package_seats(lead.series_id) == []

      assert Enum.map(PaidPackage.package_holds(lead.series_id), & &1.status) ==
               List.duplicate(:released, 4)

      assert PaidPackage.closed?(lead.series_id)

      assert PaidPackage.refunds_of(payment) ==
               [{:late_payment, PaidPackage.package_price_cents()}]
    end
  end

  defp paid_event(event_id, payment, payment_status \\ "paid") do
    %{
      "id" => event_id,
      "account" => payment.provider_account_id,
      "type" => "checkout.session.completed",
      "created" => System.os_time(:second),
      "data" => %{
        "object" => %{
          "id" => payment.provider_checkout_id,
          "client_reference_id" => payment.meeting_id,
          "payment_intent" => "pi_LATE",
          "payment_status" => payment_status,
          "amount_total" => payment.amount_cents,
          "currency" => payment.currency
        }
      }
    }
  end

  defp series_paid(series),
    do: PaidSeries.completed_event("evt_SERIES", series.id, 3 * PaidSeries.price_cents())

  defp assert_series_refused(series, payment) do
    statuses =
      Repo.all(from(m in MeetingSchema, where: m.series_id == ^series.id, select: m.status))

    assert statuses == [:expired, :expired, :expired]
    assert Repo.reload!(payment).status == :paid
    assert [%{source: :late_payment, amount_cents: refunded}] = refunds(payment)
    assert refunded == 3 * PaidSeries.price_cents()
    refute_enqueued(worker: SeriesAnnouncementWorker)
    refute_enqueued(worker: CalendarEventWorker, args: %{"action" => "create"})
  end

  defp assert_seat_refunded(payment) do
    assert %{status: :paid, participant_id: nil} = Repo.reload!(payment)
    assert [%{amount_cents: refunded}] = Seats.refunds_for(payment)
    assert refunded == payment.amount_cents
  end

  defp set_status(row, status), do: row |> Changeset.change(status: status) |> Repo.update!()

  defp refunds(payment),
    do: Repo.all(from(r in RefundSchema, where: r.booking_payment_id == ^payment.id))
end
