defmodule Tymeslot.Meetings.SessionMove do
  @moduledoc """
  The host moving a planned session (`Tymeslot.Meetings.PlannedSessions`)
  to another time, or giving it another length, with everyone booked on it.

  Upstream's host reschedule request does not fit a fixed date: it voids
  the slot for all its participants and asks each to book again, and a
  fixed-date type offers nothing to book but its other dates
  (`Tymeslot.Bookings.RescheduleSeat`). So the request is refused for a
  planned session (`Tymeslot.Bookings.Policy.can_request_reschedule?/1`),
  and the host moves it here instead: the same row, the same seats, a new
  time.

  The move is checked like planning the session: the new start lies in the
  future, the host has no other booking then, and registration closes no
  later than the start. It then owes what any rescheduled meeting does:
  the host's calendar event and the video room follow the new time, the
  reminders and the host's participant list are pinned to it again, each
  seat's calendar entry gets a new revision, and every participant (and
  their guests) is emailed the new time with an updated calendar entry,
  one job per seat
  (`Tymeslot.Notifications.Email.GroupMeetingEmails`). Guests'
  answers applied to the old time and are reset, except a decline, which
  stands until the guest answers again. A session that keeps its start and
  changes only its length owes the same; its emails state the new end.

  Whoever had not finished booking picked the old time and is not moved to
  the new one: a seat still awaiting email verification is released
  silently, and a seat hold still open for its payment is released as
  `:session_moved`, with its Stripe Checkout expired once the move has
  committed. A payment that completes anyway is refunded in full, never
  converted (`Tymeslot.Meetings.SeatHoldConversion`).
  """

  alias Tymeslot.Bookings.{CalendarJobs, SeatEffects}
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.Meetings.EmailVerification

  alias Tymeslot.Meetings.{
    GuestQueries,
    MeetingCalendarQueries,
    MeetingState,
    ParticipantQueries,
    Scheduling,
    SeatHolds,
    VideoRoomJoinUrls
  }

  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Repo
  alias Tymeslot.Workers.VideoSyncWorker

  require Logger

  @type error ::
          :session_started
          | :start_in_past
          | :invalid_registration_close
          | :invalid_duration
          | :time_conflict
          | term()

  @doc """
  Moves `session`, which `user_id` must own, to start at `starts_at`, with
  registration closing at `closes_at` (`nil`: at the new start).

  `:duration_minutes` gives it another length, held to the rule of a new date
  (`FixedDates.check_session_length/2`); without it the session keeps its
  own. `starts_at` may be the start it has, to change the length alone.

  A session of another host, or one cancelled or no longer planned by the
  time the write takes its row lock (cancelled in another tab, say), is
  refused with `{:error, :not_found}` and nothing is written or scheduled.
  """
  @spec move(Meeting.t(), integer(), DateTime.t(), DateTime.t() | nil, keyword()) ::
          {:ok, Meeting.t()} | {:error, :not_found | error()}
  def move(session, user_id, starts_at, closes_at, opts \\ [])

  def move(
        %Meeting{planned: true, organizer_user_id: user_id} = session,
        user_id,
        starts_at,
        closes_at,
        opts
      ) do
    now = Keyword.get_lazy(opts, :now, &Clock.utc_now/0)
    starts_at = DateTime.truncate(starts_at, :second)
    closes_at = closes_at && DateTime.truncate(closes_at, :second)

    with :ok <- check(session, starts_at, closes_at, now),
         {:ok, seconds} <- new_length(session, opts[:duration_minutes]),
         times = %{start_time: starts_at, end_time: DateTime.add(starts_at, seconds)},
         {:ok, {moved, released_holds}} <-
           session |> write(times, closes_at) |> log_failure(session) do
      Checkout.abandon_released_seat_holds(released_holds)
      SeatEffects.broadcast_and_invalidate(moved)
      {:ok, moved}
    end
  end

  def move(_session, _user_id, _starts_at, _closes_at, _opts), do: {:error, :not_found}

  defp check(session, starts_at, closes_at, now) do
    cond do
      MeetingState.slot_void?(session) or DateTime.compare(session.start_time, now) != :gt ->
        {:error, :session_started}

      DateTime.compare(starts_at, now) != :gt ->
        {:error, :start_in_past}

      closes_at && DateTime.compare(closes_at, starts_at) == :gt ->
        {:error, :invalid_registration_close}

      true ->
        :ok
    end
  end

  # In seconds. The length the session has is not checked: following the
  # host's calendar may have given it one no meeting type could have.
  defp new_length(session, minutes) do
    current = length_of(session)

    if minutes in [nil, div(current, 60)] do
      {:ok, current}
    else
      type = MeetingTypes.get_meeting_type(session.meeting_type_id, session.organizer_user_id)
      with :ok <- FixedDates.check_session_length(minutes, type), do: {:ok, minutes * 60}
    end
  end

  defp length_of(session), do: DateTime.diff(session.end_time, session.start_time)

  # The time, the reset reminder tracking and the next calendar revision land
  # in one write, conflict-checked against the host's other meetings as a
  # planned session is when it is added. The seats' revisions, the
  # releases and every job the move owes (the calendar event and video room at
  # the new time, the reminders, the participants' emails) go in the same
  # transaction, so a refused move changes nothing and a committed one leaves
  # nobody untold. A seat still awaiting email verification is
  # released silently with its expiry job, and an open seat hold is released
  # after the meeting row is locked (the lock order of `SeatHolds.release/2`):
  # their bookers picked the old time, and must not later confirm or pay
  # into one they never chose.
  #
  # The participants to tell are read before the ends they last heard of
  # (`notified_end_time`) are cleared. Clearing them leaves a waiting notice
  # of an end the host changed in their own calendar with nothing to say: the
  # emails of this move state the new times.
  defp write(session, times, closes_at) do
    attrs = moved_attrs(session, times, closes_at)

    Repo.transaction(fn ->
      with {:ok, moved} <-
             Scheduling.update_meeting_with_conflict_check(session, attrs,
               enforce_booking_limits: false,
               guard: &still_planned/1
             ),
           :ok = EmailVerification.release_all_held(moved.id),
           _seats = ParticipantQueries.bump_ical_sequence_for_meeting(moved.id),
           _guests = GuestQueries.reset_for_moved_session(moved.id),
           released_holds = SeatHolds.release_open_for_meeting(moved.id, :session_moved),
           participants = ParticipantQueries.list_live_for_meeting(moved.id),
           :ok = MeetingCalendarQueries.clear_notified_ends(moved.id),
           :ok = settle_seen_end(session, moved),
           {:ok, _job} <- CalendarJobs.schedule_move(moved),
           :ok <- EmailScheduler.reschedule_registration_closed(session, moved),
           :ok <- sync_video_room(moved),
           :ok <- repin_reminders(moved),
           :ok <- tell_participants(moved, session, participants) do
        {moved, released_holds}
      else
        {:error, {:refused, reason}} -> Repo.rollback(reason)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Another meeting at the new time and a session gone meanwhile are answers to
  # the host. Anything else is a move that could not be made.
  defp log_failure({:error, reason} = error, session)
       when reason not in [:time_conflict, :not_found] do
    Logger.warning("Failed to move the planned session",
      meeting_id: session.id,
      reason: LogFormat.reason(reason)
    )

    error
  end

  defp log_failure(moved_or_refused, _session), do: moved_or_refused

  defp moved_attrs(session, times, closes_at) do
    times
    |> Map.merge(%{
      registration_closes_at: closes_at,
      reminders_sent: [],
      reminder_email_sent: false,
      ical_sequence: session.ical_sequence + 1
    })
    |> Map.merge(VideoRoomJoinUrls.refreshed_join_url_attrs(session, times.start_time))
  end

  # The row as it stands under its lock must still be a live planned
  # session: the struct the host's form holds may predate a cancel.
  defp still_planned(%Meeting{planned: true} = current) do
    if MeetingState.slot_void?(current), do: {:error, :not_found}, else: :ok
  end

  defp still_planned(_current), do: {:error, :not_found}

  # A calendar write that has waited recognises an event nobody touched by the
  # end the calendar last showed and, once the start has moved, by the length
  # (`Tymeslot.Meetings.CalendarWriteTiming`). With another length, a start
  # that moves before that write is made, in this change or another, would
  # have the event pass for one the host moved, and the host told so.
  defp settle_seen_end(original, moved) do
    if length_of(original) == length_of(moved),
      do: :ok,
      else: MeetingCalendarQueries.forget_seen_calendar_end(moved.id)
  end

  defp sync_video_room(%{video_room_id: nil}), do: :ok

  defp sync_video_room(moved) do
    with {:ok, _scheduled} <- VideoSyncWorker.enqueue(moved.id, "update"), do: :ok
  end

  defp repin_reminders(moved) do
    with {:ok, _outcome} <- Orchestrator.schedule_reminder_notifications(moved, replace: true),
         do: :ok
  end

  # Each is told what changed from the end they last heard of, which is not
  # the session's when a notice of an end changed in the host's calendar had
  # yet to go out.
  defp tell_participants(moved, original, participants) do
    Enum.reduce_while(participants, :ok, fn participant, :ok ->
      from = %{
        start_time: original.start_time,
        end_time: participant.notified_end_time || original.end_time
      }

      case EmailScheduler.schedule_seat_session_moved(moved.id, participant.id, from) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end
