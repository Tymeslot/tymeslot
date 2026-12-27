defmodule Tymeslot.MeetingPayments.Webhooks.FailAndExpire do
  @moduledoc """
  Handles the two ways a checkout ends without its money: it expired unpaid
  (`:webhook_expired`), or the attendee finished it and their payment then
  failed to settle (`:webhook_async_payment_failed`).

  Both mark the `booking_payment` as `failed` and transition the meeting from
  `awaiting_payment` to `expired`, releasing the slot; neither sends an email
  or pushes a calendar event, since there is nothing to confirm. They differ
  only in the reason the status change is reported with, and the one a seat
  hold is released for.

  A paid series' one payment releases every session of the series still
  awaiting payment (`HeldMeetings.expire_series/1`), announced once, on its
  first session's topic.

  A held group seat's payment releases its hold instead (`:expired` for a
  lapsed checkout, `:failed` for a failed payment; a hold released already
  keeps its first reason) and settles the hold's meeting
  (`SeatRelease.settle_after_hold/1`): a slot only holds took expires, an
  emptied confirmed one is cancelled. Every such payment ends `failed`, so
  none stays pending to block its host's currency change.

  Either way the money is not coming, so the payment is no longer settling,
  nor to be refunded on arrival (`SettlingPaymentQueries`).

  Idempotent on `last_event_id`; safe to invoke again on the provider's retry.
  """

  require Logger

  alias Tymeslot.Bookings.SeatRelease
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.HeldMeetings
  alias Tymeslot.MeetingPayments.Provider.Checkout
  alias Tymeslot.MeetingPayments.Provider.Event
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Webhooks.LockedPayment
  alias Tymeslot.MeetingPayments.Webhooks.PaymentLookup
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Payments.Behaviours.WebhookHandler

  @type reason :: :webhook_expired | :webhook_async_payment_failed

  @doc """
  Fails the payment the checkout `event` reports was opened for, and
  releases what it held. `reason` says which of the two ends it met.
  """
  @spec handle(Event.t(Checkout.t()), reason()) :: WebhookHandler.result()
  def handle(%Event{object: %Checkout{}} = event, reason) do
    Telemetry.span_webhook(event.type, fn -> do_handle(event, reason) end)
  end

  defp do_handle(%Event{id: event_id, object: checkout} = event, reason) do
    case PaymentLookup.find_for_checkout(event) do
      nil ->
        Logger.info("No booking_payment matched for Connect event",
          event_type: event.type,
          checkout_session_id: checkout.id
        )

        {:ok, :ok}

      %BookingPaymentSchema{last_event_id: ^event_id} ->
        {:ok, :idempotent_replay}

      payment ->
        classify(run(payment, event_id, reason))
    end
  end

  defp classify(:ok), do: {:ok, :ok}
  defp classify({:error, reason}), do: {{:error, :retry_later, reason}, :error}

  # Decided from the locked rows (`LockedPayment`, then the meeting), so a
  # completion committed since the row was resolved is seen rather than
  # raced. Only a payment still `pending` can fail: one that has since been
  # paid, disputed or refunded keeps its status and its meeting.
  #
  # A payment failed already can still have its meeting awaiting payment:
  # a disconnect fails its pending payments and expires their
  # meetings in separate writes, and one whose meeting write failed leaves
  # the slot held. That meeting is expired here, with the usual side
  # effects; a failed payment whose meeting has moved on leaves it alone.
  # The event is recorded on the payment all the same, so news that its
  # checkout was finished, delivered after this, is known to be old.
  defp run(payment, event_id, reason) do
    result =
      LockedPayment.run(payment, event_id, fn
        %BookingPaymentSchema{status: :pending} = locked ->
          with {:ok, _bp} <- mark_failed(locked, event_id, reason),
               {:ok, outcome} <- release(BookingPaymentSchema.subject(locked), reason) do
            {:ok, {:failed, outcome}}
          end

        %BookingPaymentSchema{status: :failed} = locked ->
          with {:ok, _bp} <- record_failure(locked, event_id) do
            case release(BookingPaymentSchema.subject(locked), reason) do
              {:ok, %MeetingSchema{} = meeting} -> {:ok, {:failed, meeting}}
              {:ok, {:seat, %{released?: true}} = seat} -> {:ok, {:failed, seat}}
              {:ok, _unchanged} -> {:ok, {:not_pending, :failed}}
              {:error, _reason} = error -> error
            end
          end

        %BookingPaymentSchema{status: status} ->
          {:ok, {:not_pending, status}}
      end)

    announce(result, payment, event_id)
  end

  defp announce(result, payment, event_id) do
    case result do
      {:ok, :idempotent_replay} ->
        :ok

      {:ok, {:not_pending, status}} ->
        Logger.info("Connect event ignored: booking payment is no longer pending",
          payment_id: payment.id,
          event_id: event_id,
          status: status
        )

        :ok

      {:ok, {:failed, %MeetingSchema{} = meeting}} ->
        # An `awaiting_payment` booking holds its slot on the booking page as
        # well as at the submit, so expiring it has to release the cached
        # offer, exactly as confirming the payment does.
        HeldMeetings.announce_expired(meeting)

      # The payment failed but its meeting had moved on already (an
      # organiser cancelling it, say, which says nothing on the payment
      # topic), so no slot is released; an attendee still waiting on the
      # payment is told all the same.
      {:ok, {:failed, {:moved_on, meeting_id}}} ->
        HeldMeetings.broadcast(meeting_id, :expired)
        :ok

      {:ok, {:failed, {:seat, released}}} ->
        SeatRelease.announce_released(released)

      {:ok, {:failed, :unchanged}} ->
        :ok

      {:error, rollback_reason} ->
        {:error, rollback_reason}
    end
  end

  # Releases what the payment held: its meeting, every session of its
  # series (locked after the payment, series row first), or its seat hold
  # (its meeting locked before the hold). Returns the meeting to announce (a
  # series' first session), `{:seat, release}` for a hold, `{:moved_on,
  # meeting_id}` when nothing was held any more, or `:unchanged` when there
  # is no meeting.
  # A seat payment whose hold is gone has nothing left to release, and
  # never its group meeting, which other seats share.
  defp release({:seat, nil}, _reason), do: {:ok, :unchanged}

  defp release({:seat, hold_id}, reason) do
    case SeatHolds.get(hold_id) do
      %SeatHoldSchema{} = hold ->
        with {:ok, released} <-
               SeatRelease.release_hold(hold, hold_release_reason(reason)),
             do: {:ok, {:seat, released}}

      nil ->
        {:ok, :unchanged}
    end
  end

  defp release({:series, series_id}, _reason) do
    case HeldMeetings.expire_series(series_id) do
      {:ok, :expired, first} -> {:ok, first}
      {:ok, :unchanged, first_id} -> {:ok, moved_on(first_id)}
      {:error, _reason} = error -> error
    end
  end

  defp release({:meeting, meeting_id}, _reason) do
    case HeldMeetings.expire(meeting_id) do
      {:ok, :expired, meeting} -> {:ok, meeting}
      {:ok, :unchanged} -> {:ok, moved_on(meeting_id)}
      {:error, _changeset} = error -> error
    end
  end

  # Why a seat hold is released, by the reason its payment failed.
  defp hold_release_reason(:webhook_expired), do: :expired
  defp hold_release_reason(:webhook_async_payment_failed), do: :failed

  defp moved_on(nil), do: :unchanged
  defp moved_on(meeting_id), do: {:moved_on, meeting_id}

  defp record_failure(payment, event_id) do
    BookingPaymentQueries.update(payment, %{
      status: :failed,
      last_event_id: event_id,
      settling_since: nil,
      refund_on_arrival_since: nil
    })
  end

  defp mark_failed(payment, event_id, reason) do
    case record_failure(payment, event_id) do
      {:ok, updated} = result ->
        Telemetry.emit_status_changed(payment.status, updated.status, reason)
        result

      {:error, _changeset} = err ->
        err
    end
  end
end
