defmodule Tymeslot.MeetingPayments.Webhooks.SeatCheckoutCompletedLateTest do
  @moduledoc """
  `checkout.session.completed` for a seat whose hold lapsed, whose session's
  registration closed, or whose session moved or lost its type while the
  checkout was open. The seat is booked where there is still room for it,
  and refunded in full where there is not.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration
  @moduletag sync: [:mailbox, :telemetry]

  import Swoosh.TestAssertions
  import Tymeslot.Factory
  import Tymeslot.SeatCheckoutTestHelpers
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]

  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.SendBookingPaymentRefunded

  setup :enable_meeting_payments
  setup :seat_host

  describe "a lapsed hold" do
    test "with room is booked on a new meeting", ctx do
      meeting = slot(ctx, status: :expired)
      {hold, payment} = lapsed_seat(ctx, meeting, "late@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_late", payment))

      paid = Repo.reload!(payment)
      assert paid.status == :paid
      assert paid.meeting_id != meeting.id
      assert %MeetingSchema{status: :confirmed} = Repo.get!(MeetingSchema, paid.meeting_id)
      assert [%{id: participant_id}] = ParticipantQueries.list_live_for_meeting(paid.meeting_id)
      assert paid.participant_id == participant_id
      assert SeatHolds.get(hold.id).status == :converted
      refute Repo.exists?(RefundSchema)
    end

    test "without room is refunded", ctx do
      lapsed = slot(ctx, status: :expired)
      full = slot(ctx, status: :confirmed, capacity: 2)
      insert(:participant, meeting: full, email: "one@example.com")
      insert(:participant, meeting: full, email: "two@example.com")

      {hold, payment} = lapsed_seat(ctx, lapsed, "late@example.com")
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(hold.id))

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_late_full", payment))

      paid = Repo.reload!(payment)
      assert paid.status == :paid
      assert paid.participant_id == nil
      assert [_one] = refunds_for(paid)
      assert_receive :expired
      assert length(ParticipantQueries.list_live_for_meeting(full.id)) == 2
    end

    test "on a fixed-date type is refunded, not booked on a new session", ctx do
      fixed_type =
        insert(:meeting_type,
          user: ctx.user,
          max_participants: 4,
          fixed_dates: true,
          payment_required: true,
          price_cents: seat_price()
        )

      lapsed = slot(ctx, status: :expired, meeting_type_ref: fixed_type)
      {_hold, payment} = lapsed_seat(ctx, lapsed, "late@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_fixed", payment))

      assert Repo.reload!(payment).status == :paid
      assert [_one] = refunds_for(payment)
      assert Repo.aggregate(MeetingSchema, :count) == 1
    end

    test "on a date sold only with its package since is refunded once", ctx do
      package =
        insert(:meeting_type,
          user: ctx.user,
          max_participants: 4,
          fixed_dates: true,
          series_mode: :package,
          payment_required: true,
          price_cents: seat_price()
        )

      session = slot(ctx, status: :confirmed, planned: true, meeting_type_ref: package)
      {hold, payment} = lapsed_seat(ctx, session, "late@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_package", payment))
      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_package_again", payment))

      assert %{status: :paid, participant_id: nil} = Repo.reload!(payment)
      assert [%{amount_cents: amount}] = refunds_for(payment)
      assert amount == payment.amount_cents
      assert SeatHolds.get(hold.id).status == :released
      assert ParticipantQueries.list_live_for_meeting(session.id) == []
    end

    test "whose type was deleted is refunded", ctx do
      lapsed = slot(ctx, status: :expired)
      {_hold, payment} = lapsed_seat(ctx, lapsed, "late@example.com")
      Repo.delete!(ctx.meeting_type)

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_deleted", payment))

      assert Repo.reload!(payment).status == :paid
      assert [_one] = refunds_for(payment)
      assert Repo.aggregate(MeetingSchema, :count) == 1
    end
  end

  describe "a session whose registration closed" do
    # The registration check runs twice: once before anything is written,
    # and again on the locked row as the seat is taken. A session closing
    # between the two (staged by moving the clock past the close as the hold
    # is marked converted) rolls the conversion back, so the refund must run
    # in a fresh transaction rather than inside the aborted one.
    test "mid-conversion refunds the seat in a fresh transaction", ctx do
      closes_at = DateTime.add(ctx.start_time, -1, :day)
      session = slot(ctx, status: :confirmed, planned: true, registration_closes_at: closes_at)
      {hold, payment} = lapsed_seat(ctx, session, "late@example.com")

      ClockHelpers.freeze_clock(DateTime.add(closes_at, -60, :second))
      close_registration_on_conversion(DateTime.add(closes_at, 60, :second))

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_closing", payment))

      paid = Repo.reload!(payment)
      assert paid.status == :paid
      assert paid.participant_id == nil
      assert [_one] = refunds_for(paid)
      assert %{status: :released, released_reason: :expired} = SeatHolds.get(hold.id)
      assert ParticipantQueries.list_live_for_meeting(session.id) == []
    end

    test "since a hold was taken still books it", ctx do
      session =
        slot(ctx,
          status: :confirmed,
          planned: true,
          registration_closes_at: DateTime.add(DateTime.utc_now(:second), -3600, :second)
        )

      {hold, payment} = held_seat(ctx, session, email: "early@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_reserved", payment))

      assert Repo.reload!(payment).status == :paid

      assert [%{email: "early@example.com"}] =
               ParticipantQueries.list_live_for_meeting(session.id)

      assert SeatHolds.get(hold.id).status == :converted
      assert refunds_for(payment) == []
    end

    test "refunds a lapsed hold", ctx do
      session =
        slot(ctx,
          status: :confirmed,
          planned: true,
          registration_closes_at: DateTime.add(DateTime.utc_now(:second), -3600, :second)
        )

      {_hold, payment} = lapsed_seat(ctx, session, "late@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_closed", payment))

      assert Repo.reload!(payment).status == :paid
      assert [_one] = refunds_for(payment)
      assert ParticipantQueries.list_live_for_meeting(session.id) == []
    end
  end

  # The journey the move-release exists for: a booker opens Checkout for a
  # planned session, the host moves it, and the booker pays anyway. They are
  # seated nowhere, refunded in full and emailed the refund.
  test "a payment completing after its session moved is refunded, and the booker told", ctx do
    Application.put_env(:swoosh, :shared_test_process, self())
    on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)
    TestMocks.setup_calendar_mocks()

    fixed_type =
      insert(:meeting_type,
        user: ctx.user,
        name: "Planned Class",
        max_participants: 4,
        fixed_dates: true,
        payment_required: true,
        price_cents: seat_price()
      )

    {:ok, session} = PlannedSessions.add(fixed_type, ctx.user.id, ctx.start_time)

    {hold, payment} =
      held_seat(ctx, session, [email: "payer@example.com", start_time: session.start_time],
        attendee_name: "Pat Payer",
        attendee_email: "payer@example.com",
        provider_charge_id: "ch_MOVED"
      )

    StripeStub.stub(:expire_checkout_session, StripeFixtures.object("checkout_session_expired"))

    assert {:ok, moved} =
             PlannedSessions.move(
               session,
               ctx.user.id,
               DateTime.add(ctx.start_time, 2, :day),
               nil
             )

    assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_after_move", payment))

    paid = Repo.reload!(payment)
    assert paid.status == :paid
    assert paid.participant_id == nil
    assert ParticipantQueries.list_live_for_meeting(moved.id) == []
    assert %{status: :released, released_reason: :session_moved} = SeatHolds.get(hold.id)

    assert [refund] = refunds_for(paid)
    assert refund.amount_cents == seat_price()
    StripeStub.expect(:create_refund, StripeStubResponses.refund("re_MOVED"))
    assert :ok = perform_job(ExecuteRefund, %{refund_id: refund.id})
    assert Repo.reload!(payment).status == :refunded

    assert [email_job] = all_enqueued(worker: SendBookingPaymentRefunded)
    assert :ok = SendBookingPaymentRefunded.perform(%{email_job | attempt: 1})

    assert_email_sent(fn email ->
      assert email.to == [{"Pat Payer", "payer@example.com"}]
      assert email.subject =~ "Refund Issued"
    end)
  end

  defp close_registration_on_conversion(later) do
    test_pid = self()
    handler_id = "close-registration-#{inspect(make_ref())}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:tymeslot, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid and metadata[:source] == "seat_holds" and
               metadata[:query] =~ ~r/^UPDATE .*"status" = /,
             do: ClockHelpers.freeze_clock(later)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end
end
