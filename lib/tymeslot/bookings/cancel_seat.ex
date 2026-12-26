defmodule Tymeslot.Bookings.CancelSeat do
  @moduledoc """
  Cancels a single participant's seat on a group meeting, from their
  tokenised management link.

  The transaction locks the meeting row `FOR UPDATE` before cancelling the
  participant, so it serialises against `GroupScheduling.book_seat/3`, which
  takes the same lock. That ordering is what makes "am I the last leaver?" a
  safe question to ask: without it, two participants cancelling at once each
  see the other still live and neither cancels the meeting, and a booker can
  slip onto a slot that is about to be cancelled.

  Cancelling the participant also stops their guests counting towards seats
  (seat maths only counts guests of live participants) and makes their RSVP
  links inert (`Tymeslot.Meetings.Guests` refuses RSVPs for cancelled
  participants).

  `Tymeslot.Bookings.SeatRelease.cancel_if_emptied/2` decides in that same
  transaction, under that same lock, whether the slot is now empty. Every
  email, calendar change and integration notice this owes is a job queued with
  it, so the seat is given up with all of them or not at all:

    * last leaver: the meeting is cancelled with the seat (calendar event
      deleted, organiser notified). The leaver still gets their own
      seat-cancellation email from here, since they are no longer a live
      recipient of the meeting; the organiser is not emailed twice.
    * last leaver beside held seats (bookers yet to verify their address):
      the meeting is held for verification again rather than cancelled, and
      ends for the organiser exactly as a cancelled one does, while each held
      seat keeps its own deadline. To the leaver and the organiser this reads as the last
      leaver's case.
    * the slot already held: the organiser was told then that the meeting is
      off, so only the leaver is emailed, and the held slot has no calendar
      event to refresh.
    * seats remain: the host calendar event is refreshed so its participant
      list matches the live participants, and both the participant and the
      organiser are emailed.

  A seat-availability broadcast and an availability-cache invalidation are
  published after commit in every case, and the seat is counted as one
  cancelled booking (`Tymeslot.Bookings.Telemetry.booking_cancelled/1`),
  whether or not it empties the meeting.

  A seat of a series is also the series' last seat to come when its booker
  gives it up last: the series is then closed (`BookingSeries.maybe_close/1`).
  Giving up every remaining seat of a series at once goes through
  `cancel_in_transaction/2` and `finish/2` instead (`BookingSeries.Cancel`).
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Bookings.RefusalLog
  alias Tymeslot.Bookings.SeatRelease
  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.PackageSeat
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.GroupMeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema, as: Participant
  alias Tymeslot.Meetings.SeatBroadcast
  alias Tymeslot.Meetings.SeatLookup
  alias Tymeslot.Notifications.Events.Seats
  alias Tymeslot.Repo

  @doc """
  Cancels the seat behind `management_token`.

  Refuses what `Tymeslot.Meetings.SeatLookup.fetch_cancellable_seat/1`
  refuses: an unknown token (`:not_found`), a seat already given up or moved
  (`:already_cancelled`), a meeting the host cancelled
  (`:meeting_cancelled`), a meeting under way or over
  (`:meeting_started`, `:meeting_past`), and one date of a package
  (`:part_of_package`), which is cancelled only with the rest.
  """
  @spec execute(String.t()) ::
          {:ok, :seat_cancelled | :meeting_cancelled} | {:error, term()}
  def execute(management_token) when is_binary(management_token) do
    with {:ok, %{participant: participant, meeting: meeting}} <-
           SeatLookup.fetch_live_seat(management_token),
         :ok <- PackageSeat.check_separate(participant),
         :ok <- check_cancellable(meeting) do
      participant |> cancel_seat() |> close_series(participant)
    end
  end

  defp check_cancellable(meeting) do
    meeting
    |> SeatLookup.check_cancellable()
    |> RefusalLog.log(meeting, "Seat cancellation blocked by policy")
  end

  @typedoc "A seat given up in the caller's transaction, for `finish/2`."
  @type released :: %{
          meeting: Meeting.t(),
          participant: Participant.t(),
          outcome:
            {:cancelled, Meeting.t()} | {:held, Meeting.t()} | :already_held | :seats_remain
        }

  @doc """
  Gives up `participant`'s seat inside the caller's transaction, under its
  meeting's row lock, and cancels the meeting with it when no live seat
  remains (`SeatRelease.cancel_if_emptied/2`). Queues what that owes: the
  emptied meeting's cancellation or the host event's refresh, the
  seat-cancellation emails, and the seat's `meeting.cancelled` for
  integrations.

  Refuses, for the caller to roll back, what `execute/1` refuses once it holds
  the lock (`:already_cancelled`, `:meeting_cancelled`), and any job that
  cannot be queued; the caller has checked the meeting has not started. A date
  of a package is not refused here: the caller is giving up the package, or
  the date is going whoever holds it.

  `emails: false` schedules no email, for the seat or for a meeting it
  emptied, for a caller that tells both sides itself, and
  `integrations: false` tells no integration, for a caller that tells them
  itself (`Tymeslot.BookingSeries.Cancel`).

  Once the transaction has committed, the caller owes a `finish/2` on each
  result.
  """
  @spec cancel_in_transaction(Participant.t(), keyword()) ::
          {:ok, released()} | {:error, term()}
  def cancel_in_transaction(%Participant{} = participant, opts \\ []) do
    # The lock serialises with `book_seat/3`, which takes it before it counts
    # seats, so a booker cannot slip in mid-cancellation, and with a second
    # cancel of this same seat, whose caller may have read it live before
    # either took the lock. Liveness is therefore read again under it: the
    # loser must not re-cancel the seat and re-run the last leaver's effects
    # against a meeting already finalised.
    #
    # So is the meeting: a host who cancelled it since has already told every
    # participant it is off, so this seat is refused as `:meeting_cancelled`,
    # as `RescheduleSeat` refuses a move off it. The seat is checked first, so
    # the loser of two cancels of the last seat still reads as
    # `:already_cancelled` once the winner has cancelled the meeting.
    locked = GroupMeetingQueries.lock_for_update(participant.meeting_id)

    with {:ok, current} <- ParticipantQueries.get(participant.id),
         :ok <- ensure_live(current),
         :ok <- ensure_meeting_on(locked),
         {:ok, cancelled} <- ParticipantQueries.cancel(current),
         {:ok, outcome} <- SeatRelease.cancel_if_emptied(locked, opts),
         :ok <- refresh_event(locked, outcome),
         {:ok, _scheduled} <-
           Seats.seat_cancelled(locked, cancelled, [slot: slot_outcome(outcome)] ++ opts) do
      {:ok, %{meeting: locked, participant: cancelled, outcome: outcome}}
    end
  end

  defp refresh_event(meeting, :seats_remain) do
    with {:ok, _scheduled} <- CalendarJobs.schedule_job(meeting, "update"), do: :ok
  end

  defp refresh_event(_meeting, _ended), do: :ok

  # What the seat's cancellation emails say of the slot. The organiser's one
  # email about the last leaver says the slot is empty and free (`:freed`),
  # or, when held seats keep its time, that the meeting is cancelled
  # (`:held`); when it was held already they were told then, and this seat's
  # goes to its leaver alone (`:already_held`). The meeting-level cancellation
  # of an emptied meeting sends the organiser nothing, see `MeetingEmails`.
  defp slot_outcome({:cancelled, _meeting}), do: :freed
  defp slot_outcome({:held, _meeting}), do: :held
  defp slot_outcome(:already_held), do: :already_held
  defp slot_outcome(:seats_remain), do: :goes_ahead

  @doc """
  What follows a seat `cancel_in_transaction/2` gave up, once the caller's
  transaction has committed: the seat offered again, and the cancelled
  booking counted. `by` says who gave the seat up.
  """
  @spec finish(released(), :booker | :host) :: :ok
  def finish(%{meeting: meeting}, by \\ :booker) do
    publish_seat_change(meeting)
    Telemetry.booking_cancelled(by)
  end

  defp close_series({:ok, _outcome} = result, %Participant{series_id: series_id})
       when is_binary(series_id) do
    BookingSeries.maybe_close(series_id)
    result
  end

  defp close_series(result, _participant), do: result

  defp ensure_live(%{cancelled_at: nil}), do: :ok
  defp ensure_live(_participant), do: {:error, :already_cancelled}

  defp ensure_meeting_on(%{status: :cancelled}), do: {:error, :meeting_cancelled}
  defp ensure_meeting_on(%{}), do: :ok
  defp ensure_meeting_on(nil), do: {:error, :not_found}

  defp cancel_seat(participant) do
    result =
      Repo.transaction(fn ->
        case cancel_in_transaction(participant) do
          {:ok, released} -> released
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, released} ->
        finish(released)

        {:ok,
         if(released.outcome == :seats_remain, do: :seat_cancelled, else: :meeting_cancelled)}

      {:error, reason} = error ->
        log_refusal(participant, reason)
        error
    end
  end

  defp log_refusal(participant, :already_cancelled) do
    Logger.info("Seat already cancelled by a concurrent request",
      meeting_id: participant.meeting_id,
      participant_id: participant.id
    )
  end

  defp log_refusal(participant, :meeting_cancelled) do
    Logger.info("Meeting cancelled by the organiser before the seat could be",
      meeting_id: participant.meeting_id,
      participant_id: participant.id
    )
  end

  defp log_refusal(participant, reason) do
    Logger.error("Failed to cancel seat",
      meeting_id: participant.meeting_id,
      participant_id: participant.id,
      reason: LogFormat.reason(reason)
    )
  end

  # A freed seat changes both the seat count on the slot and, for the last
  # leaver, the slot's availability itself. Neither is visible until the
  # cached availability for the organiser is dropped.
  defp publish_seat_change(meeting) do
    Availability.changed(meeting.organizer_user_id)
    SeatBroadcast.broadcast_seat_change(meeting.meeting_type_id)
    :ok
  end
end
