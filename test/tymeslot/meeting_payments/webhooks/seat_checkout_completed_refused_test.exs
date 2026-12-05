defmodule Tymeslot.MeetingPayments.Webhooks.SeatCheckoutCompletedRefusedTest do
  @moduledoc """
  `checkout.session.completed` for a seat that cannot be taken: its meeting
  cancelled, its hold gone, its slot colliding, its host leaving, its email
  already seated, or its conversion failing for good. The money was taken,
  so each records a refund of it and seats no one.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :integration
  @moduletag sync: :app_env

  import ExUnit.CaptureLog
  import Tymeslot.Factory
  import Tymeslot.SeatCheckoutTestHelpers
  import Tymeslot.StripeConnectTestHelpers, only: [enable_meeting_payments: 1]

  alias Ecto.Changeset
  alias Tymeslot.MeetingPayments.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Repo

  setup :enable_meeting_payments
  setup :seat_host

  test "a payment for a seat on a cancelled meeting is refunded", ctx do
    meeting = slot(ctx, status: :cancelled)
    {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")

    assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_cancelled", payment))

    paid = Repo.reload!(payment)
    assert paid.status == :paid
    assert [_one] = refunds_for(paid)
    assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
    assert ParticipantQueries.list_live_for_meeting(meeting.id) == []
  end

  # The hold is deleted (on the booker's erasure, say) while the checkout is
  # open: the seat payment is refunded, and the group meeting other seats
  # share is never confirmed by it.
  test "a payment whose hold is gone is refunded and confirms nothing", ctx do
    meeting = slot(ctx)
    {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")
    event = completed_event("evt_hold_gone", payment)
    Repo.delete!(hold)

    assert :ok = CheckoutSessionCompleted.handle(event)

    paid = Repo.reload!(payment)
    assert %{status: :paid, seat_hold_id: nil} = paid
    assert [_one] = refunds_for(paid)
    assert Repo.reload!(meeting).status == :awaiting_payment
    assert calendar_creates(ctx.user, meeting.id) == []
  end

  # The hold-only group meeting is outside the confirmed-slot unique index
  # until its first paid seat confirms it, and the organiser's confirmed
  # one-to-one at the same start collides with it then. Postgres aborts the
  # whole webhook transaction, so the refund is recorded in a fresh one.
  test "a seat whose slot collides with a confirmed meeting is refunded, not left pending",
       ctx do
    insert(:meeting,
      organizer_user: ctx.user,
      start_time: ctx.start_time,
      end_time: DateTime.add(ctx.start_time, 30, :minute),
      status: :confirmed
    )

    meeting = slot(ctx)
    {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")

    event = completed_event("evt_collision", payment)
    assert :ok = CheckoutSessionCompleted.handle(event)

    paid = Repo.reload!(payment)
    assert paid.status == :paid
    assert paid.last_event_id == "evt_collision"
    assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
    assert Repo.get!(MeetingSchema, meeting.id).status == :expired
    assert ParticipantQueries.list_live_for_meeting(meeting.id) == []

    assert :ok = CheckoutSessionCompleted.handle(event)
    assert [_one] = refunds_for(paid)
  end

  test "a host pending deletion takes no paid seat", ctx do
    meeting = slot(ctx)
    {_hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")

    ctx.user
    |> Changeset.change(deletion_scheduled_at: DateTime.add(DateTime.utc_now(:second), 7, :day))
    |> Repo.update!()

    assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_leaving", payment))

    paid = Repo.reload!(payment)
    assert paid.status == :paid
    assert [_one] = refunds_for(paid)
    assert ParticipantQueries.list_live_for_meeting(meeting.id) == []
  end

  # The booker's email has a free seat on the meeting already, which only
  # the insert finds, having written: the conversion rolls back.
  test "a seat whose email is already booked on the meeting is refunded", ctx do
    meeting = slot(ctx, status: :confirmed)
    insert(:participant, meeting: meeting, email: "payer@example.com")
    {hold, payment} = held_seat(ctx, meeting, email: "payer@example.com")

    assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_twice", payment))

    paid = Repo.reload!(payment)
    assert paid.status == :paid
    assert [_one] = refunds_for(paid)
    assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
    assert length(ParticipantQueries.list_live_for_meeting(meeting.id)) == 1
  end

  test "a seat whose conversion can never succeed is refunded rather than retried", ctx do
    meeting = slot(ctx, status: :confirmed)
    insert(:participant, meeting: meeting, email: "seated@example.com")
    # The factory skips the hold's changeset, so the participant's refuses it.
    {hold, payment} = held_seat(ctx, meeting, email: "not-an-email")

    log =
      capture_log(fn ->
        assert :ok = CheckoutSessionCompleted.handle(completed_event("evt_invalid", payment))
      end)

    assert log =~ "seat conversion failed for good"
    paid = Repo.reload!(payment)
    assert paid.status == :paid
    assert [_one] = refunds_for(paid)
    assert %{status: :released, released_reason: :failed} = SeatHolds.get(hold.id)
  end
end
