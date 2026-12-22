defmodule Tymeslot.Bookings.Cancel.Transition do
  @moduledoc """
  The status flip of `Tymeslot.Bookings.Cancel`: a meeting's row cancelled,
  with the seats still awaiting email verification and its open checkout,
  and what follows once that has committed.

  It checks no policy and runs none of a cancellation's other side
  effects: only `Tymeslot.Bookings.Cancel` calls it, and everything else
  cancels a meeting through that module.
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.MeetingConflictQueries
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.MeetingTransitionQueries
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Repo

  @doc """
  Cancels `meeting`'s row, recording `cancellation_reason` (`nil` for
  none). Without `on_cancelled` the flip commits on its own. With it, the
  flip and `on_cancelled` (given the cancelled meeting, returning
  `{:ok, settled}` or `{:error, reason}`, which rolls both back) commit
  together.

  Once committed, the slot is offered again and the bookings ended
  counted as cancelled by `by` (`Telemetry.booking_cancelled/2`); inside a
  caller's transaction, that caller does both once it commits.

  Returns `{:ok, meeting, settled}`, `settled` being `nil` without a
  callback, or `{:error, reason}`: `:already_cancelled` when a concurrent
  request cancelled the row first.

  For a session its host planned, that transaction takes the organiser's
  schedule lock before anything else. The session may be a date of a package,
  whose payment books every date under that lock, and whose open holds
  `on_cancelled` releases on the other dates too.

  `guard`, for a cancellation with `on_cancelled`, runs next, before any row
  is locked. Its `{:error, reason}` cancels nothing and is returned.
  """
  @spec cancel(
          Meeting.t(),
          String.t() | nil,
          (Meeting.t() -> {:ok, term()} | {:error, term()}) | nil,
          Telemetry.cancelled_by(),
          (-> :ok | {:error, term()})
        ) :: {:ok, Meeting.t(), term()} | {:error, term()}
  def cancel(meeting, cancellation_reason, on_cancelled, by, guard \\ fn -> :ok end)

  def cancel(meeting, cancellation_reason, nil, by, _guard) do
    with {:ok, updated_meeting, bookings} <- transition_to_cancelled(meeting, cancellation_reason) do
      committed(updated_meeting, bookings, by)
      {:ok, updated_meeting, nil}
    end
  end

  def cancel(meeting, cancellation_reason, on_cancelled, by, guard)
      when is_function(on_cancelled, 1) do
    result =
      Repo.transaction(fn ->
        with :ok <- lock_schedule(meeting),
             :ok <- guard.(),
             {:ok, updated_meeting, bookings} <-
               transition_to_cancelled(meeting, cancellation_reason),
             {:ok, settled} <- on_cancelled.(updated_meeting) do
          {updated_meeting, bookings, settled}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, {updated_meeting, bookings, settled}} ->
        committed(updated_meeting, bookings, by)
        {:ok, updated_meeting, settled}

      {:error, _reason} = error ->
        error
    end
  end

  defp lock_schedule(%Meeting{planned: true, organizer_user_id: organizer_id}),
    do: MeetingConflictQueries.lock_organizer_schedule(organizer_id)

  defp lock_schedule(_meeting), do: :ok

  # Inside a caller's transaction (`Tymeslot.BookingSeries.Cancel`) nothing
  # has committed yet, and a rollback would leave the slot offered and the
  # bookings counted for a cancellation that never happened.
  defp committed(meeting, bookings, by) do
    if not MeetingDeliveryQueries.in_transaction?() do
      Availability.changed(meeting.organizer_user_id)
      Telemetry.booking_cancelled(by, bookings)
    end

    :ok
  end

  # The status flip is guarded (see `MeetingTransitionQueries.transition_to_cancelled/2`):
  # `meeting` may be a copy read before a concurrent cancellation committed,
  # and only the caller whose write actually cancelled the row goes on to
  # delete the calendar event and tell everyone. The loser gets
  # `{:error, :already_cancelled}` and does nothing further. `cancel/5`
  # offers the slot again and counts the bookings ended once the flip has
  # committed (`committed/3`).
  #
  # A group slot's seats still awaiting email verification go with it, in the
  # same transaction and after the slot row (the lock order every seat
  # transition keeps), silently: nobody but each held booker knew of them,
  # and a seat left live on a cancelled slot could later be confirmed into it.
  defp transition_to_cancelled(meeting, cancellation_reason) do
    changes =
      Enum.reject(
        [
          cancelled_at: DateTime.truncate(Clock.utc_now(), :second),
          cancellation_reason: cancellation_reason
        ],
        fn {_key, value} -> is_nil(value) end
      )

    case cancel_with_held_seats(meeting, changes) do
      {:ok, {updated_meeting, bookings}} ->
        Logger.info("Meeting status updated to cancelled",
          meeting_id: meeting.id,
          cancellation_reason: cancellation_reason
        )

        {:ok, updated_meeting, bookings}

      {:error, :already_cancelled} = error ->
        Logger.info("Meeting was already cancelled by a concurrent request",
          meeting_id: meeting.id
        )

        error

      {:error, reason} = error ->
        Logger.error("Failed to cancel meeting",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        error
    end
  end

  # A booking cancelled while its checkout is open has the checkout closed
  # by a job committed with the cancellation, so its attendee cannot pay for
  # it afterwards, and Stripe is not called under these locks. A payment
  # that completes before the close is refunded in full when it does
  # (`Tymeslot.MeetingPayments.Webhooks.CheckoutCompleted`).
  defp cancel_with_held_seats(meeting, changes) do
    Repo.transaction(fn ->
      unpaid? = locked_awaiting_payment?(meeting.id)

      with {:ok, cancelled} <-
             MeetingTransitionQueries.transition_to_cancelled(meeting.id, changes),
           bookings = bookings_ended(cancelled, unpaid?),
           :ok <- EmailVerification.release_all_held(cancelled.id),
           :ok <- Checkout.schedule_checkout_close(meeting) do
        {cancelled, bookings}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Read from the row under its lock: the caller's copy may predate a payment
  # that has since confirmed the booking, and the flip overwrites the status.
  defp locked_awaiting_payment?(meeting_id) do
    case MeetingQueries.get_meeting_for_update(meeting_id) do
      {:ok, locked} -> MeetingState.awaiting_payment?(locked)
      {:error, :not_found} -> false
    end
  end

  # Counted under the row lock, as `Telemetry.booking_created/2` counted
  # them: each seat still booked on a group meeting, but neither a paid hold
  # in checkout nor a seat awaiting email verification, counted only once
  # paid or verified; and a one-to-one meeting unless it is still unpaid.
  defp bookings_ended(meeting, unpaid?) do
    cond do
      Meetings.group?(meeting) -> ParticipantQueries.count_live_for_meeting(meeting.id)
      unpaid? -> 0
      true -> 1
    end
  end
end
