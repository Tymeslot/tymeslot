defmodule Tymeslot.Bookings.SeatRelease do
  @moduledoc """
  Cancels a group meeting once its last seat has been released, unless the
  host planned it (`Tymeslot.Meetings.PlannedSessions`): a planned session
  stays when it empties.

  Both ways of leaving a slot — `Tymeslot.Bookings.CancelSeat` and
  `Tymeslot.Bookings.RescheduleSeat` — end with the same question: was that
  the last live participant, and if so, does the meeting itself go away?

  Asking it outside a lock gets the wrong answer twice over. Two participants
  leaving at once each see the other still live, so neither cancels and a
  confirmed meeting survives with nobody on it; and a booker can take a seat
  in the window between the leaver committing and the meeting being cancelled,
  losing their seat to a cancellation they never saw. `cancel_if_emptied/2`
  therefore locks the meeting row `FOR UPDATE` and re-counts under that lock,
  which is the same lock `Tymeslot.Meetings.GroupScheduling.book_seat/3` takes
  before it counts seats. Whoever gets there second sees the other's work.

  It runs in the transaction that gives the seat up, and queues there what the
  meeting's end owes (`Tymeslot.Bookings.Cancel.settle_cancellation/2`: the
  calendar event, the video room, the notifications). The seat, its meeting
  and those jobs therefore go together or not at all.

  A paid seat hold (`Tymeslot.Meetings.SeatHolds`) that lapses or fails
  asks the same question through `release_hold/2`, which settles the
  meeting with `settle_after_hold/1`: a slot only holds created goes away
  as an unpaid booking does, by expiring.

  ## Held seats outlive the last counting one

  A seat awaiting its booker's email verification is not live in the sense
  above: nobody but its booker knows of it. When the last live seat leaves a
  slot that still holds such seats, the slot is not cancelled, since that
  would void a held booker's link inside their own window because of
  somebody else. It is held for verification again (`:awaiting_verification`,
  as a slot whose only seats are held always is), and each held seat keeps
  its own deadline: the first to be verified brings the slot back to life
  (`Tymeslot.Bookings.SlotActivation`), and the last to lapse or be
  released voids it (`Tymeslot.Meetings.EmailVerification.expire_seat/1`).
  A seat verifying meanwhile waits on the same row lock, so it finds the
  slot either still confirmed or already held.

  A slot held already is left be (`:already_held`), since a held slot ends
  only through its held seats. The meeting was over for the organiser from
  the moment it was held, so nothing more is owed to them or to the calendar.

  To the organiser and the integrations the meeting is over, exactly as if
  it had been cancelled: the leaving seat's own email and event say so, and
  what the confirmed slot had goes with it (calendar event, video room,
  reminders, pending room creation). The slot row is
  reset to what a held slot carries: a verification deadline (its held
  seats' latest), no video room, and a new calendar identity, so that the
  event a later activation creates is a new event rather than the deleted
  one written again, which a provider keeping deleted events by id (Google)
  refuses. A pending reschedule request is cleared with the rest: it asked
  the confirmed guests, now gone, for a new time, and left standing it would
  void the slot's time, so that no held seat could be verified. The slot
  keeps its `email_verified_at`, or takes one if it was confirmed without a
  verified seat (a first seat the meeting type did not gate, a hold's
  payment), as the record that the organiser knew of the meeting and was
  told it was cancelled: its status hides it while held, and should its last held seat
  lapse it ends as the cancelled meeting it was to them, in their history,
  rather than as a hold nobody saw. The same holds when its last held seat
  leaves it to seat holds alone (`:awaiting_payment` again) and the last of
  those lapses: `settle_after_hold/1` ends it `:cancelled`, not `:expired`,
  and nothing more is announced.
  """

  alias Ecto.UUID
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.SeatEffects
  alias Tymeslot.Bookings.Workers.RescheduleRequestExpiryWorker
  alias Tymeslot.Clock
  alias Tymeslot.Jobs
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.GroupMeetingQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingTransitionQueries
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Meetings.VideoRoomRelease
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Repo
  alias Tymeslot.Workers.VideoRoomWorker

  @type settlement ::
          {:ok, :kept}
          | {:ok, :expired, Meeting.t()}
          | {:ok, :cancelled, Meeting.t()}
          | {:ok, :voided, Meeting.t()}
          | {:ok, :held, Meeting.t()}

  @typedoc """
  A released hold, for `announce_released/1` once its transaction commits:
  the meeting as locked before the release, whether this release freed the
  hold (`false` when it was no longer held), and how the meeting settled.
  """
  @type hold_release :: %{
          hold_id: binary(),
          meeting: Meeting.t() | nil,
          released?: boolean(),
          settled: settlement()
        }

  @doc """
  Inside the caller's transaction and under `meeting`'s row lock, when no live
  participant remains on it and no seat is held for a booker paying for one
  (`Tymeslot.Meetings.SeatHolds`): cancels it, or holds it for verification
  again when held seats remain (see the module doc), and queues what that
  owes. `{:held, meeting}` carries the meeting as it was before, still naming
  the calendar event and video room it let go of. A slot already held for
  verification is left to its held seats (`:already_held`).

  `opts` are those of `Tymeslot.Bookings.Cancel.settle_cancellation/2`.

  An `{:error, reason}` is the caller's to roll back: its transaction must not
  commit unless the meeting ends with it (a seat move has already treated the
  old meeting's time as free). Once it has committed, the caller drops the
  organiser's cached availability.
  """
  @spec cancel_if_emptied(Meeting.t(), keyword()) ::
          {:ok, {:cancelled, Meeting.t()} | {:held, Meeting.t()} | :already_held | :seats_remain}
          | {:error, term()}
  def cancel_if_emptied(%Meeting{} = meeting, opts \\ []) do
    locked = GroupMeetingQueries.lock_for_update(meeting.id)

    cond do
      is_nil(locked) or locked.status == :cancelled ->
        {:ok, :seats_remain}

      # A session the host planned exists because it was planned, not because
      # somebody booked it, so it stays open when its last participant leaves
      # (`Tymeslot.Meetings.PlannedSessions`).
      locked.planned ->
        {:ok, :seats_remain}

      # Held for its bookers yet to verify their address: it ends when its
      # last held seat lapses or is released
      # (`Tymeslot.Meetings.EmailVerification.expire_seat/1`), never here.
      locked.status == :awaiting_verification ->
        {:ok, :already_held}

      ParticipantQueries.count_live_for_meeting(meeting.id) > 0 ->
        {:ok, :seats_remain}

      # A booker mid-checkout holds a seat as a participant does: the
      # meeting stays for them, and settles once the hold converts or is
      # released (`settle_after_hold/1`).
      SeatHolds.seats_held(meeting.id) > 0 ->
        {:ok, :seats_remain}

      true ->
        vacate(locked, ParticipantQueries.latest_held_deadline(meeting.id), opts)
    end
  end

  # What a cancelled slot's cancellation undoes, for one held again, bar the
  # announcement, which is the leaving seat's (see the module doc): the
  # calendar event, the video room, the reminders, any room creation not yet
  # run, and the expiry of a reschedule request the slot no longer carries.
  # `confirmed_meeting` is the slot as it was before, so that the jobs still
  # name its event and room.
  defp settle_return_to_held(confirmed_meeting) do
    with :ok <- Meetings.release_calendar_event(confirmed_meeting),
         :ok <- release_video_room(confirmed_meeting) do
      Jobs.delete_meeting_jobs(VideoRoomWorker, confirmed_meeting.id)
      Jobs.delete_meeting_jobs(RescheduleRequestExpiryWorker, confirmed_meeting.id)
      Events.slot_returned_to_held(confirmed_meeting)
    end
  end

  # A held seat keeps a confirmed slot, held again. A slot with no held seat
  # is cancelled. A group slot is only ever confirmed here, as
  # `cancel_if_emptied/2` leaves a held one to its seats; a slot in any other
  # status is cancelled too, its held seats going with it rather than
  # outliving a slot `SlotActivation` could not bring back.
  defp vacate(%Meeting{status: :confirmed} = slot, %DateTime{} = deadline, _opts),
    do: return_to_held(slot, deadline)

  defp vacate(slot, _deadline, opts) do
    :ok = EmailVerification.release_all_held(slot.id)

    with {:ok, {:cancelled, cancelled}} = result <- flip_to_cancelled(slot),
         :ok <- Cancel.settle_cancellation(cancelled, opts),
         do: result
  end

  defp flip_to_cancelled(meeting) do
    attrs = %{status: :cancelled, cancelled_at: DateTime.truncate(Clock.utc_now(), :second)}

    case MeetingQueries.update_meeting_status(meeting, attrs) do
      {:ok, cancelled} -> {:ok, {:cancelled, cancelled}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Settles the group meeting `meeting_id` once a seat hold on it has been
  converted or released, inside the caller's transaction and under the
  meeting's row lock:

    * seats still held or a live participant, or a session the host
      planned: `{:ok, :kept}`;
    * nobody left on a meeting still awaiting payment (a slot only holds
      ever took): expired as an unpaid booking is, `{:ok, :expired, meeting}`,
      for `announce_released/1` after commit; or, for one its organiser was
      told of and then told was cancelled (it carries `email_verified_at`,
      see the module doc), cancelled with nothing more to announce,
      `{:ok, :voided, meeting}`;
    * nobody left on a confirmed meeting: cancelled as `cancel_if_emptied/2`
      cancels it, `{:ok, :cancelled, meeting}`, or, when seats awaiting email
      verification remain, held for verification again,
      `{:ok, :held, meeting}` (the meeting as it was).

  A caller that releases the hold in the same transaction locks the meeting
  first (`release_hold/2` does).
  """
  @spec settle_after_hold(binary()) :: settlement() | {:error, term()}
  def settle_after_hold(meeting_id) when is_binary(meeting_id) do
    meeting_id
    |> GroupMeetingQueries.lock_for_update()
    |> settle_locked()
  end

  defp settle_locked(nil), do: {:ok, :kept}
  defp settle_locked(%Meeting{planned: true}), do: {:ok, :kept}

  defp settle_locked(%Meeting{} = meeting) do
    cond do
      SeatHolds.seats_held(meeting.id) > 0 -> {:ok, :kept}
      ParticipantQueries.count_live_for_meeting(meeting.id) > 0 -> {:ok, :kept}
      meeting.status == :awaiting_payment -> end_unpaid(meeting)
      meeting.status == :confirmed -> cancel_emptied(meeting)
      true -> {:ok, :kept}
    end
  end

  defp end_unpaid(%Meeting{email_verified_at: %DateTime{}} = meeting) do
    case flip_to_cancelled(meeting) do
      {:ok, {:cancelled, cancelled}} -> {:ok, :voided, cancelled}
      {:error, _reason} = error -> error
    end
  end

  defp end_unpaid(meeting), do: expire_held(meeting)

  defp expire_held(meeting) do
    case Checkout.expire_held_meeting(meeting.id) do
      {:ok, :expired, expired} -> {:ok, :expired, expired}
      {:ok, :unchanged} -> {:ok, :kept}
      {:error, _reason} = error -> error
    end
  end

  defp cancel_emptied(meeting) do
    case vacate(meeting, ParticipantQueries.latest_held_deadline(meeting.id), []) do
      {:ok, {:cancelled, cancelled}} -> {:ok, :cancelled, cancelled}
      {:ok, {:held, confirmed}} -> {:ok, :held, confirmed}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Releases `hold` for `reason` and settles its meeting
  (`settle_after_hold/1`), inside the caller's transaction. Locks the
  meeting before the hold, after any payment row the caller holds. A hold
  no longer held keeps its first outcome; its meeting is settled all the
  same. Pass the result to `announce_released/1` once committed.

  A hold of a package releases all of it (`SeatHolds.release/2`). Its dates
  are planned sessions, kept when they empty, so none is locked or settled,
  and the release is announced as the lead's, once.
  """
  @spec release_hold(SeatHoldSchema.t(), SeatHoldSchema.release_reason()) ::
          {:ok, hold_release()} | {:error, term()}
  def release_hold(%SeatHoldSchema{series_id: series_id} = hold, reason)
      when is_binary(series_id) do
    {:ok, released} = SeatHolds.release(hold, reason)
    lead = if released == :unchanged, do: hold, else: released

    {:ok,
     %{
       hold_id: lead.id,
       meeting: package_date(lead),
       released?: released != :unchanged,
       settled: {:ok, :kept}
     }}
  end

  def release_hold(%SeatHoldSchema{} = hold, reason) do
    meeting = GroupMeetingQueries.lock_for_update(hold.meeting_id)
    {:ok, released} = SeatHolds.release(hold, reason)

    case settle_after_hold(hold.meeting_id) do
      {:error, _reason} = error ->
        error

      settled ->
        {:ok,
         %{
           hold_id: hold.id,
           meeting: meeting,
           released?: released != :unchanged,
           settled: settled
         }}
    end
  end

  # Read only to say whose availability changed.
  defp package_date(%SeatHoldSchema{meeting_id: meeting_id}) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} -> meeting
      {:error, :not_found} -> nil
    end
  end

  @doc """
  Releases a hold whose payment never completed (its checkout could not be
  opened, or its outcome never arrived), as one transaction: its pending
  payment failed first (`Checkout.fail_seat_payment/1`), then the hold
  released as `:failed` (`release_hold/2`), and announced once committed.
  """
  @spec release_unpaid_hold(SeatHoldSchema.t()) :: {:ok, hold_release()} | {:error, term()}
  def release_unpaid_hold(%SeatHoldSchema{} = hold) do
    result =
      Repo.transaction(fn ->
        with {:ok, _payment} <- Checkout.fail_seat_payment(hold.id),
             {:ok, released} <- release_hold(hold, :failed) do
          released
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, released} <- result do
      :ok = announce_released(released)
      result
    end
  end

  @doc """
  Announces a released hold (`release_hold/2`) once its transaction has
  committed: the slot's seats offered again, and, when this release freed the
  hold, the booker's payment page told the hold is gone. A hold no longer
  held was announced by whoever settled it first (a conversion, or an
  earlier release), so nothing goes to its topic a second time.
  """
  @spec announce_released(hold_release()) :: :ok
  def announce_released(%{hold_id: hold_id, meeting: meeting} = release) do
    if meeting, do: SeatEffects.broadcast_and_invalidate(meeting)
    if release.released?, do: SeatHolds.broadcast(hold_id, :expired)
    :ok
  end

  # A held slot carries no room and no calendar event; a fresh
  # `calendar_uid` with no `provider_event_id` is what makes the next
  # activation's calendar job a create of a new event. The old event's
  # calendar (`calendar_integration_id`, `calendar_path`) stays, for the job
  # deleting it, and `email_verified_at` is kept or set as the module doc
  # says.
  defp return_to_held(meeting, deadline) do
    changes = [
      email_verified_at: meeting.email_verified_at || DateTime.truncate(Clock.utc_now(), :second),
      verification_deadline_at: deadline,
      reschedule_requested_at: nil,
      calendar_uid: UUID.generate(),
      provider_event_id: nil,
      provider_event_ical_uid: nil,
      meeting_url: nil,
      video_room_id: nil,
      video_room_ical_uid: nil,
      video_provider: nil,
      organizer_video_url: nil,
      attendee_video_url: nil,
      video_room_enabled: false,
      video_room_created_at: nil,
      video_room_not_found_at: nil,
      video_room_expires_at: nil
    ]

    with {:ok, _held} <-
           MeetingTransitionQueries.transition_to_awaiting_verification(meeting.id, changes),
         :ok <- settle_return_to_held(meeting) do
      {:ok, {:held, meeting}}
    end
  end

  defp release_video_room(%Meeting{video_room_id: nil}), do: :ok
  defp release_video_room(%Meeting{organizer_user_id: nil}), do: :ok

  defp release_video_room(meeting) do
    with {:ok, _scheduled} <- VideoRoomRelease.release(meeting), do: :ok
  end
end
