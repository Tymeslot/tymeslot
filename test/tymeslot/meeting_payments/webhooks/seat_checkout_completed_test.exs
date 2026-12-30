defmodule Tymeslot.MeetingPayments.Webhooks.SeatCheckoutCompletedTest do
  @moduledoc """
  `checkout.session.completed` for a seat held on a group meeting: the paid
  seat becomes a participant, with its side effects, once only, however the
  event is delivered. Refusals are in `SeatCheckoutCompletedRefusedTest`,
  payments outliving their hold or session in `SeatCheckoutCompletedLateTest`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration

  import Tymeslot.Factory
  import Tymeslot.SeatCheckoutTestHelpers
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.ChargeDisputeCreated
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.ChargeRefunded
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeWebhookFixtures
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.WebhookWorker

  setup :enable_meeting_payments
  setup :seat_host

  describe "a paid seat" do
    test "becomes a participant and is announced", ctx do
      meeting = slot(ctx)
      {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(hold.id))

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_seat_paid", payment))

      paid = Repo.reload!(payment)
      assert paid.status == :paid
      assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)
      assert participant.email == "payer@example.com"
      assert paid.participant_id == participant.id
      assert paid.meeting_id == meeting.id
      assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed

      participant_id = participant.id
      assert_receive {:paid, ^participant_id}
      assert [_one] = seat_confirmations(ctx.user, participant.id)
    end

    test "fires one seat-booked automation", ctx do
      insert(:webhook, user: ctx.user, events: ["meeting.created"])
      meeting = slot(ctx)
      {_hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_automation", payment))

      assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)

      run_channel_fanout()
      assert [job] = all_enqueued(worker: WebhookWorker)
      assert job.args["event_type"] == "meeting.created"
      assert job.args["meeting_id"] == meeting.id
      assert job.args["participant_id"] == participant.id
    end

    test "schedules the calendar event when first, and does not when second", ctx do
      meeting = slot(ctx)
      {_first_hold, first} = held_seat(ctx, meeting, email: "first@example.com")
      {_second_hold, second} = held_seat(ctx, meeting, email: "second@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_first", first))
      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_second", second))

      assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 2
      assert [_one] = calendar_creates(ctx.user, meeting.id)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => meeting.id}
      )
    end

    test "never broadcasts on the meeting topic", ctx do
      meeting = slot(ctx)
      {_hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")
      Phoenix.PubSub.subscribe(Tymeslot.PubSub, Checkout.payment_topic(meeting.id))

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_quiet", payment))

      assert Repo.reload!(payment).status == :paid
      refute_receive :paid
    end
  end

  describe "delivery" do
    test "a replay of the same event is idempotent", ctx do
      meeting = slot(ctx)
      {_hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")
      event = completed_event("evt_replayed", payment)

      assert :ok = CheckoutSessionCompleted.handle(event)
      assert :ok = CheckoutSessionCompleted.handle(event)

      assert [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)
      assert [_one] = seat_confirmations(ctx.user, participant.id)
    end

    test "a second event for a paid seat is a no-op", ctx do
      meeting = slot(ctx)
      {_hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_one", payment))
      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_two", payment))

      assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 1
      assert Repo.reload!(payment).last_event_id == "evt_one"
      refute Repo.exists?(RefundSchema)
    end

    test "a seat session is found by its reference when its id was never attached", ctx do
      meeting = slot(ctx)

      {_hold, payment} =
        held_seat(ctx, meeting, [email: "payer@example.com"], provider_checkout_id: nil)

      event = completed_event("evt_by_reference", payment, %{"id" => "cs_never_attached"})

      assert :ok = CheckoutSessionCompleted.handle(event)
      assert Repo.reload!(payment).status == :paid
      assert [_participant] = ParticipantQueries.list_live_for_meeting(meeting.id)
    end

    test "an amount that does not match the seats is skipped", ctx do
      meeting = slot(ctx)
      {_hold, payment} = held_seat(ctx, meeting, email: "payer@example.com", seats: 1)

      event = completed_event("evt_short", payment, %{"amount_total" => seat_price() - 1})

      assert :ok = CheckoutSessionCompleted.handle(event)
      assert Repo.reload!(payment).status == :pending
      assert ParticipantQueries.list_live_for_meeting(meeting.id) == []
    end
  end

  # Before the completion names the seat's charge or payment intent, only the
  # intent's own metadata ties a refund or a dispute to the seat.
  describe "a charge event overtaking its seat's completion" do
    test "a full refund is recorded, and the completion then books no seat", ctx do
      meeting = slot(ctx)
      {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")
      stub_seat_intent(payment)
      StripeStub.stub(:list_refunds, StripeFixtures.list([]))

      assert :ok =
               ChargeRefunded.handle(
                 charge_event("charge.refunded", payment, %{
                   "id" => "ch_early",
                   "amount" => seat_price(),
                   "amount_captured" => seat_price(),
                   "amount_refunded" => seat_price(),
                   "currency" => payment.currency,
                   "refunds" => nil
                 })
               )

      assert %{status: :refunded, refunded_amount_cents: 2500, paid_at: nil} =
               Repo.reload!(payment)

      assert SeatHolds.get(hold.id).status == :held

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_after_refund", payment))

      assert %{status: :refunded, paid_at: %DateTime{}, participant_id: nil} =
               Repo.reload!(payment)

      assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
      assert ParticipantQueries.list_live_for_meeting(meeting.id) == []
      assert refunds_for(payment) == []
    end

    test "a dispute is recorded, and the seat is then booked as disputed", ctx do
      meeting = slot(ctx)
      {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")
      stub_seat_intent(payment)

      assert :ok =
               ChargeDisputeCreated.handle(
                 charge_event("charge.dispute.created", payment, %{
                   "id" => "dp_early",
                   "charge" => "ch_early",
                   "amount" => seat_price()
                 })
               )

      assert %{status: :disputed, provider_dispute_id: "dp_early", paid_at: nil} =
               Repo.reload!(payment)

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_after_dispute", payment))

      assert [%{id: participant_id}] = ParticipantQueries.list_live_for_meeting(meeting.id)

      assert %{status: :disputed, paid_at: %DateTime{}, participant_id: ^participant_id} =
               Repo.reload!(payment)

      assert SeatHolds.get(hold.id).status == :converted
    end
  end

  # A refund made at Stripe can be reported while the seat's payment is still
  # pending, so the completion finds it refunded already.
  describe "a seat refunded before its completion" do
    test "in part is booked, and stays partially refunded", ctx do
      meeting = slot(ctx)

      {hold, payment} =
        held_seat(ctx, meeting, [email: "payer@example.com"],
          status: :partially_refunded,
          refunded_amount_cents: 1000
        )

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_part", payment))

      paid = Repo.reload!(payment)
      assert %{status: :partially_refunded, refunded_amount_cents: 1000} = paid
      assert %DateTime{} = paid.paid_at
      assert [%{id: participant_id}] = ParticipantQueries.list_live_for_meeting(meeting.id)
      assert paid.participant_id == participant_id
      assert SeatHolds.get(hold.id).status == :converted
      assert refunds_for(paid) == []
    end

    test "in full is not booked, its hold released with nothing left to refund", ctx do
      meeting = slot(ctx)

      {hold, payment} =
        held_seat(ctx, meeting, [email: "payer@example.com"],
          status: :refunded,
          refunded_amount_cents: seat_price()
        )

      Phoenix.PubSub.subscribe(Tymeslot.PubSub, SeatHolds.topic(hold.id))

      LogCapture.attach(scope: :test)
      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_whole", payment))
      assert %{meta: %{refund: :already_refunded}} = LogCapture.await_log("seat not booked")

      paid = Repo.reload!(payment)
      assert %{status: :refunded, participant_id: nil} = paid
      assert %DateTime{} = paid.paid_at
      assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
      assert ParticipantQueries.list_live_for_meeting(meeting.id) == []
      assert Repo.get!(MeetingSchema, meeting.id).status == :expired
      assert refunds_for(paid) == []
      assert_receive :expired
    end
  end

  # These exercise the checkout webhook for a seat whose charge was disputed
  # before the completion arrived, not the dispute webhooks themselves.
  describe "a seat captured already disputed" do
    test "is booked and stays disputed", ctx do
      meeting = slot(ctx)
      {hold, payment} = held_seat(ctx, meeting, [email: "payer@example.com"], status: :disputed)

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_disputed", payment))

      paid = Repo.reload!(payment)
      assert paid.status == :disputed
      assert %DateTime{} = paid.paid_at
      assert [%{id: participant_id}] = ParticipantQueries.list_live_for_meeting(meeting.id)
      assert paid.participant_id == participant_id
      assert SeatHolds.get(hold.id).status == :converted
      assert refunds_for(paid) == []

      # Stripe redelivering the completion after the dispute books nothing twice.
      assert :ok =
               CheckoutSessionCompleted.handle(completed_event("evt_disputed_again", payment))

      assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 1
    end

    test "refused for a full slot releases the hold, its refund left to the dispute", ctx do
      meeting = slot(ctx, status: :confirmed, capacity: 2)
      insert(:participant, meeting: meeting, email: "one@example.com")
      insert(:participant, meeting: meeting, email: "two@example.com")
      {hold, payment} = held_seat(ctx, meeting, [email: "payer@example.com"], status: :disputed)

      assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_disputed_full", payment))

      paid = Repo.reload!(payment)
      assert paid.status == :disputed
      assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
      assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
      assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 2
      assert [%{status: :failed, failure_code: "under_dispute"}] = refunds_for(paid)
    end
  end

  # The intent as Stripe holds it for a seat: its metadata is what the
  # checkout session was opened with, naming the seat's meeting too.
  defp stub_seat_intent(payment) do
    StripeStub.stub(
      :retrieve_payment_intent,
      StripeFixtures.object("payment_intent_with_latest_charge", %{
        "id" => "pi_#{payment.seat_hold_id}",
        "metadata" => %{
          "seat_hold_id" => payment.seat_hold_id,
          "meeting_id" => payment.meeting_id
        }
      })
    )
  end

  defp charge_event(type, payment, object) do
    type
    |> StripeWebhookFixtures.event()
    |> Map.merge(%{"id" => "evt_early", "account" => account()})
    |> update_in(["data", "object"], fn recorded ->
      recorded
      |> Map.merge(%{"payment_intent" => "pi_#{payment.seat_hold_id}"})
      |> Map.merge(object)
    end)
  end
end
