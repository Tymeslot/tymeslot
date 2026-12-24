defmodule Tymeslot.MeetingPayments.Workers.ReconcileUnopenedCheckoutsTest do
  @moduledoc """
  The bookings `ReconcileAwaitingPayments` releases because nobody can pay
  for them. No test stubs Stripe, so any request made for one fails it.
  Polling the checkouts that did open is in `ReconcileAwaitingPaymentsTest`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :payments
  @moduletag :integration

  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments.HeldMeetings
  alias Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  setup do
    now = DateTime.utc_now(:second)

    %{
      host: insert(:user),
      stale: DateTime.add(now, -2, :hour),
      fresh: DateTime.add(now, -40, :minute)
    }
  end

  defp held(ctx, attrs \\ []) do
    insert(
      :meeting,
      Keyword.merge(
        [organizer_user_id: ctx.host.id, status: :awaiting_payment, updated_at: ctx.stale],
        attrs
      )
    )
  end

  defp payment(ctx, attrs),
    do:
      insert(
        :booking_payment,
        Keyword.merge([host_user_id: ctx.host.id, inserted_at: ctx.stale], attrs)
      )

  defp status(meeting), do: Repo.reload!(meeting).status

  test "releases a booking whose payment was never recorded, telling nobody", ctx do
    meeting = held(ctx)
    Phoenix.PubSub.subscribe(Tymeslot.PubSub, HeldMeetings.topic(meeting.id))
    assert MeetingQueries.count_awaiting_payment_for_organizer(ctx.host.id) == 1

    assert {:ok, %{released: 1, reconciled: 0, skipped: 0, errors: 0}} =
             perform_job(ReconcileAwaitingPayments, %{})

    assert status(meeting) == :expired
    # What a change of the host's currency waits for.
    assert MeetingQueries.count_awaiting_payment_for_organizer(ctx.host.id) == 0
    assert_receive :expired
    refute_enqueued(worker: EmailWorker)

    assert {:ok, %{released: 0}} = perform_job(ReconcileAwaitingPayments, %{})
  end

  test "releases a booking whose checkout never opened, and fails its payment", ctx do
    meeting = held(ctx)
    payment = payment(ctx, meeting: meeting, provider_checkout_id: nil)

    assert {:ok, %{released: 1}} = perform_job(ReconcileAwaitingPayments, %{})

    assert status(meeting) == :expired
    assert Repo.reload!(payment).status == :failed
  end

  test "releases a booking whose payment failed without releasing it", ctx do
    meeting = held(ctx)
    payment(ctx, meeting: meeting, status: :failed, provider_checkout_id: "cs_FAILED")

    assert {:ok, %{released: 1}} = perform_job(ReconcileAwaitingPayments, %{})
    assert status(meeting) == :expired
  end

  test "releases every session of a series at once, counted as one", ctx do
    series = insert(:booking_series, organizer_user: ctx.host)

    sessions =
      for position <- 1..2, do: held(ctx, series_id: series.id, series_position: position)

    payment = payment(ctx, meeting: nil, series_id: series.id, provider_checkout_id: nil)

    assert {:ok, %{released: 1}} = perform_job(ReconcileAwaitingPayments, %{})

    assert Enum.map(sessions, &status/1) == [:expired, :expired]
    assert Repo.reload!(payment).status == :failed
  end

  test "leaves a booking alone while its checkout could still be paid", ctx do
    just_held = held(ctx, updated_at: ctx.fresh)
    just_opening = held(ctx)
    payment(ctx, meeting: just_opening, provider_checkout_id: nil, inserted_at: ctx.fresh)

    assert {:ok, %{released: 0, skipped: 0}} = perform_job(ReconcileAwaitingPayments, %{})

    assert Enum.map([just_held, just_opening], &status/1) == [
             :awaiting_payment,
             :awaiting_payment
           ]
  end

  # Its session was opened although its id was never saved, and the attendee
  # finished it with a payment that takes days.
  test "leaves a booking whose payment is settling to its outcome", ctx do
    meeting = held(ctx)
    payment = payment(ctx, meeting: meeting, settling_since: ctx.stale, provider_checkout_id: nil)

    assert {:ok, %{released: 0, skipped: 0}} = perform_job(ReconcileAwaitingPayments, %{})
    assert status(meeting) == :awaiting_payment
    assert Repo.reload!(payment).status == :pending
  end

  test "leaves a series whose checkout is open alone", ctx do
    series = insert(:booking_series, organizer_user: ctx.host)
    session = held(ctx, series_id: series.id, series_position: 1)

    payment(ctx,
      meeting: nil,
      series_id: series.id,
      provider_checkout_id: "cs_SERIES_OPEN",
      inserted_at: ctx.fresh
    )

    assert {:ok, %{released: 0, skipped: 0}} = perform_job(ReconcileAwaitingPayments, %{})
    assert status(session) == :awaiting_payment
  end

  test "leaves a group meeting to the sweep of its seat holds", ctx do
    meeting =
      insert(:group_meeting,
        organizer_user_id: ctx.host.id,
        status: :awaiting_payment,
        updated_at: ctx.stale
      )

    assert {:ok, %{released: 0}} = perform_job(ReconcileAwaitingPayments, %{})
    assert status(meeting) == :awaiting_payment
  end
end
