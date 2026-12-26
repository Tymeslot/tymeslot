defmodule Tymeslot.Notifications.Events do
  @moduledoc """
  The notification events of a meeting: what each one owes its people (emails
  and reminders) and the host's automations (webhooks, Telegram, Slack).

  Everything owed is a job, so an event is raised in the transaction that
  makes the change it announces: the change and its announcement then commit
  together or not at all. `{:error, reason}` is the caller's cue to roll back,
  with nothing queued; it is returned only where a retry can help. A meeting
  that can never be emailed answers `{:ok, :not_sendable}`, and its other
  announcements are queued.

  What cannot be undone by a rollback (broadcasts, cache invalidation,
  provider calls) does not belong here: the caller runs it after its commit.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.Notifications.Events.Guard
  alias Tymeslot.Notifications.Events.Seats
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Notifications.Recipients
  alias Tymeslot.Repo
  alias Tymeslot.Workers.ChannelFanoutWorker

  @doc """
  Handles meeting creation event.

  Raised once per booking (a reschedule into the approval gate is the one
  exception, below). A booking with a video room defers this
  event to `Tymeslot.Workers.VideoRoomWorker` so the payload can carry the join
  link, and that job announces the booking without one if the room is taking
  too long — a room that then arrives on a later attempt would otherwise fan
  the event out a second time, to every email, webhook, Telegram chat and Slack
  channel subscribed to it.

  The booking's announcement is claimed first, so two callers racing cannot
  both raise it. The claim, the confirmation emails, the reminders and the
  integration fan-out commit together or not at all, so an error releases the
  claim for a retry, and a retry can never announce the booking twice.

  A booking can win the claim a second time in one case: a reschedule sent it
  back into the approval gate, which frees the claim so the host's approval of
  the new time still gets the invitee their emails and reminders. To the
  integration channels that booking is not new, so webhooks, Telegram and
  Slack receive `meeting.rescheduled` for it instead, and `meeting.created`
  fires once per meeting across its whole life. Nor is it confirmed a second
  time: only its reminders are scheduled here, and
  `Tymeslot.Meetings.Approval` sends the reschedule notice, which stands in
  for a confirmation that had not gone out.

  Options:

    * `:emails` - `false` claims the announcement and schedules the
      reminders, but sends no confirmation emails: an occurrence of a
      booking series, whose booker and host are told about the whole series
      in one email instead. The claim still matters, so that a later
      reschedule of the occurrence is announced as a reschedule.
    * `:integrations` - `false` drops the `meeting.created` fan-out, for
      a series occurrence announced whole by `meeting.series_created`
      (`Tymeslot.BookingSeries.Automation`); a `meeting.rescheduled` stays.
  """
  @spec meeting_created(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def meeting_created(meeting, opts \\ []) do
    emails? = Keyword.get(opts, :emails, true)
    created = if integrations?(opts), do: :meeting_created

    all_or_nothing(fn ->
      case MeetingDeliveryQueries.claim_announcement(Map.get(meeting, :id)) do
        {:ok, :first_announcement} -> announce_meeting_created(meeting, created, emails?)
        # The reschedule notice tells its people (see above).
        {:ok, :re_announcement} -> announce_meeting_created(meeting, :meeting_rescheduled, false)
        :already_announced -> already_announced(meeting)
      end
    end)
  end

  # Joins the caller's transaction, or runs in one of its own.
  defp all_or_nothing(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:ok, result} -> result
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Takes over the announcement of a confirmed booking that moves before it was
  announced, while the job making its video room still holds that
  announcement (`Tymeslot.Workers.VideoRoom.Announcement`). The notice of
  the move tells its people all a confirmation would, and a confirmation
  beside it would name the new time as if nothing had moved.

  Claims the announcement, so that the job raises none, and queues the
  `meeting.created` still owed to the integrations: called before the move's
  own `meeting.rescheduled` is raised, they hear of a booking before they
  hear that it moved. Nothing is owed for a booking announced before.

  `booked_for` is the start the booking had before the move. The
  `meeting.created` is queued with it, so that a chat integration which
  hears of moves too is sent the move alone, and one which does not is still
  sent the booking (`Tymeslot.Workers.ChatMessageJob.still_owed/3`).

  For the transaction that writes the new time and its reminders, holding the
  meeting's row lock, so that the job announces either the old booking before
  the move or nothing.
  """
  @spec take_over_announcement(MeetingSchema.t(), DateTime.t()) :: :ok | {:error, term()}
  def take_over_announcement(
        %MeetingSchema{status: :confirmed, announced_at: nil} = meeting,
        %DateTime{} = booked_for
      ) do
    with false <- MeetingSchema.group?(meeting),
         {:ok, :first_announcement} <- MeetingDeliveryQueries.claim_announcement(meeting.id) do
      ChannelFanoutWorker.enqueue(:meeting_created, %{meeting | start_time: booked_for})
    else
      _announced_or_per_seat -> :ok
    end
  end

  def take_over_announcement(%MeetingSchema{}, %DateTime{}), do: :ok

  defp integrations?(opts), do: Keyword.get(opts, :integrations, true)

  defp already_announced(meeting) do
    Logger.info("Meeting already announced, skipping the created event",
      meeting_id: Map.get(meeting, :id)
    )

    {:ok, :already_announced}
  end

  # `channel_event` is what webhooks, Telegram and Slack are told, nil for
  # nothing; the email and reminder fan-out is the same for both.
  defp announce_meeting_created(meeting, channel_event, emails?) do
    result =
      :meeting_created
      |> Guard.send_notifications(meeting, fn ->
        schedule_created_notifications(meeting, emails?)
      end)
      |> Guard.retryable_only(:meeting_created, meeting)

    with {:ok, _scheduled} <- result,
         :ok <- tell_integrations(channel_event, meeting),
         do: result
  end

  defp schedule_created_notifications(meeting, true),
    do: Orchestrator.schedule_meeting_notifications(meeting)

  # `{:ok, :not_sendable}` (a meeting that cannot be emailed) passes through
  # as it is, as `schedule_meeting_notifications/1` reports it.
  defp schedule_created_notifications(meeting, false) do
    case Orchestrator.schedule_reminder_notifications(meeting) do
      :ok -> {:ok, :reminders_scheduled}
      {:ok, _outcome} = outcome -> outcome
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Handles a booking request being raised on a meeting type requiring approval.

  Fires `meeting.requested` rather than `meeting.created`. Consumers already
  read `meeting.created` as "a confirmed booking exists", and a held request
  is not one; it fires later, when the host approves. Meeting types without
  approval are unaffected and keep firing `meeting.created` on submission.

  `opts[:previous_start_time]` is passed on to the request emails by a
  reschedule that sent a confirmed booking back into the gate.

  `emails: false` queues nothing: a session of a booking series, whose
  request is sent once for the whole series, to people and automations alike
  (`Tymeslot.BookingSeries.Approval.request_in_transaction/1`).
  """
  @spec meeting_requested(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def meeting_requested(meeting, opts \\ []) do
    if Keyword.get(opts, :emails, true),
      do: all_or_nothing(fn -> schedule_request(meeting, opts) end),
      else: {:ok, :requested_with_series}
  end

  # A held request reaches the integrations once, as the meeting: only a solo
  # booking is ever held for the host.
  defp schedule_request(meeting, opts) do
    result =
      :meeting_requested
      |> Guard.send_notifications(meeting, fn ->
        Orchestrator.schedule_request_notifications(meeting, opts)
      end)
      |> Guard.retryable_only(:meeting_requested, meeting)

    with {:ok, _scheduled} <- result,
         :ok <- ChannelFanoutWorker.enqueue(:meeting_requested, meeting),
         do: result
  end

  @doc """
  Announces a video-room job's outcome for its meeting: the full
  `meeting_created/1` event for a solo meeting, or, for a group meeting,
  releasing every live seat's own confirmation email.

  A group meeting never raises `meeting_created/1` here.
  `Seats.seat_booked/3` fans its webhook/Telegram/Slack integrations
  out per seat at booking time, and `Tymeslot.Bookings.SeatEffects` schedules
  the reminders once, at whichever seat's booking created the meeting.
  Raising the full event on top of that would duplicate both, with a payload
  carrying no attendee at all, since a group meeting row has none of its own.

  Only the confirmation email was ever waiting on this: exactly one seat's,
  for a fresh booking, but releasing every live seat is safe. The job
  `Tymeslot.Notifications.Orchestrator.schedule_seat_confirmation/2`
  enqueues is uniqued on `(meeting_id, participant_id)`, and should a late
  release enqueue one anyway, the seat's own sent markers
  (`confirmation_sent_at`, `organizer_notified_at`) stop it sending again.

  Returns `{:error, reason}` when a solo meeting's emails could not be
  queued; nothing was announced, so the job retries.
  """
  @spec announce_video_room_outcome(term()) :: :ok | {:error, term()}
  def announce_video_room_outcome(meeting) do
    if MeetingSchema.group?(meeting) do
      Seats.release_confirmations(meeting)
    else
      with {:ok, _result} <- meeting_created(meeting), do: :ok
    end
  end

  @doc """
  Handles a booking request the host refused.

  Distinct from `meeting_cancelled/1` even though the stored status is the
  same. A cancellation tells the invitee a confirmed meeting is off; a decline
  tells them a request was never accepted, and sending the cancellation email
  here would refer to a booking they were explicitly told was not one.

  `emails: false` (here, in `meeting_request_expired/2` and in
  `meeting_cancelled/2`) skips the emails and runs only the integration
  fan-out. A booking series released whole calls neither: its people and
  its automations are told once for the whole series
  (`Tymeslot.BookingSeries.Approval`).
  """
  @spec meeting_declined(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def meeting_declined(meeting, opts \\ []),
    do: request_ended(meeting, :meeting_declined, :declined, opts)

  @doc """
  Handles a booking request nobody answered before its deadline.
  """
  @spec meeting_request_expired(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def meeting_request_expired(meeting, opts \\ []),
    do: request_ended(meeting, :meeting_request_expired, :expired, opts)

  defp request_ended(meeting, event, variant, opts) do
    result =
      if Keyword.get(opts, :emails, true) do
        Guard.send_notifications(event, meeting, fn ->
          Orchestrator.send_request_outcome_notifications(meeting, variant)
        end)
      else
        {:ok, :announced_with_series}
      end

    ChannelFanoutWorker.enqueue(event, meeting)

    result
  end

  @doc """
  Handles meeting cancellation event.

  For a group meeting, integrations hear one `meeting.cancelled` per seat
  still live when it was cancelled: the host calling the whole slot off
  cancels every one of those bookings, and the participant rows are left
  live by it. An emptied slot cancelled by its last leaver has no live seat
  left, and `Seats.seat_cancelled/3` already announced that seat.

  `integrations: false` tells no integration: a session cancelled with the
  rest of its series, announced whole by `meeting.series_cancelled`.

  `acted_by:` (`Tymeslot.Notifications.Actor`) is who cancelled it, for the
  Telegram and Slack messages.

  `seat_refund:` (`Tymeslot.Meetings.Cancellation.seat_refund/0`) is
  passed on to the organiser's cancellation email of a group session the
  host cancelled: whether its paid seats are refunded, how many and how
  much.
  """
  @spec meeting_cancelled(term(), keyword()) :: {:ok, term()} | {:error, term()}
  def meeting_cancelled(meeting, opts \\ []) do
    # Send email notifications
    result =
      if Keyword.get(opts, :emails, true),
        do: cancellation_emails(meeting, opts),
        else: {:ok, :announced_with_series}

    # Cancel pending reminders — a cancellation event already tells us the
    # slot is void, so call the canceller directly. Failures are logged but
    # never fail the cancellation itself.
    cancel_reminders(meeting)

    if integrations?(opts),
      do: tell_integrations(:meeting_cancelled, meeting, opts[:acted_by])

    result
  end

  @doc """
  The email step of `meeting_cancelled/2` alone, for the transaction that
  cancels `meeting`: the emails are then owed once the cancellation is, whatever
  becomes of the process. The rest is owed after the commit, by
  `meeting_cancelled/2` with `emails: false`.

  An error is one a retry can help, for the caller to roll back. A meeting that
  can never be emailed answers `{:ok, :not_sendable}`.
  """
  @spec schedule_cancellation_emails(MeetingSchema.t(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def schedule_cancellation_emails(meeting, opts \\ []) do
    case Recipients.validate(meeting, :recipients) do
      :ok ->
        meeting
        |> cancellation_emails(opts)
        |> Guard.retryable_only(:meeting_cancelled, meeting)

      {:error, reason} ->
        Logger.error("Cancelled meeting cannot be emailed",
          meeting_id: meeting.id,
          reason: reason
        )

        {:ok, :not_sendable}
    end
  end

  defp cancellation_emails(meeting, opts) do
    Guard.send_notifications(:meeting_cancelled, meeting, fn ->
      Orchestrator.send_cancellation_notifications(meeting, Keyword.take(opts, [:seat_refund]))
    end)
  end

  @doc """
  Handles a group slot held for email verification again, its last counting
  seat gone while held seats remain (`Tymeslot.Bookings.SeatRelease`): its
  pending reminders are cancelled. Nothing is announced here. The leaving
  seat's own event tells the organiser and the integrations, as it does for
  a last leaver whose slot is cancelled, and nobody else was on the slot.
  """
  @spec slot_returned_to_held(term()) :: :ok
  def slot_returned_to_held(meeting), do: cancel_reminders(meeting)

  @doc """
  Handles meeting rescheduling event.

  `opts` are passed on to the reschedule emails: `moved_by: :host` marks a
  move the host made in their own calendar, which the organiser's copy says
  instead of blaming the attendee. `acted_by:` (`Tymeslot.Notifications.Actor`)
  says who moved it in the Telegram and Slack messages, and `acted_by: :host`
  in the organiser's copy too.
  """
  @spec meeting_rescheduled(term(), term(), keyword()) :: {:ok, term()} | {:error, term()}
  def meeting_rescheduled(updated_meeting, original_meeting, opts \\ []) do
    all_or_nothing(fn ->
      # The reminders are not touched here: whoever moves the meeting pins
      # them to the new time itself.
      result =
        schedule_emails(:meeting_rescheduled, updated_meeting, :booking, fn ->
          Orchestrator.send_reschedule_notifications(updated_meeting, original_meeting, opts)
        end)

      with {:ok, _scheduled} <- result,
           :ok <- tell_integrations(:meeting_rescheduled, updated_meeting, opts[:acted_by]),
           do: result
    end)
  end

  @doc """
  Handles the host approving the new time of a booking that was confirmed
  before a reschedule sent it back into the gate: its people get the reschedule
  notice (`Orchestrator.send_reapproval_notifications/1`). The integrations
  hear of the move from `meeting_created/2`. Nothing is owed for a first
  approval.
  """
  @spec meeting_reapproved(term()) :: {:ok, term()} | {:error, term()}
  def meeting_reapproved(%{first_announced_at: nil}), do: {:ok, :not_a_move}

  def meeting_reapproved(meeting) do
    schedule_emails(:meeting_rescheduled, meeting, :booking, fn ->
      Orchestrator.send_reapproval_notifications(meeting)
    end)
  end

  # The email step of an event. A meeting that can never be emailed, however
  # often it is retried, answers `{:ok, :not_sendable}`: an error rolls the
  # change back, which would refuse it for good.
  defp schedule_emails(event, meeting, scope, fun) do
    case Recipients.validate(meeting, scope) do
      :ok ->
        event
        |> Guard.send_notifications(meeting, fun)
        |> Guard.retryable_only(event, meeting)

      {:error, reason} ->
        Logger.error("Meeting cannot be emailed, nothing scheduled",
          event: event,
          meeting_id: meeting.id,
          reason: reason
        )

        {:ok, :not_sendable}
    end
  end

  @doc """
  Handles an organizer's reschedule request: the current time slot becomes
  void, so any pending reminder jobs still pointing at it are cancelled.
  Rebooking (`meeting_rescheduled/2`) recreates them.

  Unlike the other event handlers here, failures are NOT swallowed: voiding
  the slot is a correctness invariant the caller (`Bookings.RescheduleRequest`)
  must be able to react to, not a best-effort side notification.
  """
  @spec reschedule_requested(term()) :: :ok | {:error, term()}
  def reschedule_requested(meeting) do
    cancel_reminders_strict(meeting)
  end

  # Webhooks, Telegram and Slack, told by one job per event. A meeting-level
  # event on a group meeting reaches them once per live seat, each as that
  # seat's booking: the slot row has no attendee, and one event for it would
  # name nobody.
  defp tell_integrations(event, meeting, acted_by \\ nil)

  defp tell_integrations(nil, _meeting, _acted_by), do: :ok

  defp tell_integrations(event, meeting, acted_by) do
    if MeetingSchema.group?(meeting) do
      # Every seat's event fires at the same moment, so they share one count.
      seats_taken = ParticipantQueries.count_seats_taken(meeting.id)

      meeting.id
      |> ParticipantQueries.list_live_for_meeting()
      |> Enum.reduce_while(:ok, fn seat, :ok ->
        view = SeatView.at_event(meeting, seat, seats_taken)

        case ChannelFanoutWorker.enqueue(event, view, acted_by) do
          :ok -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    else
      ChannelFanoutWorker.enqueue(event, meeting, acted_by)
    end
  end

  defp cancel_reminders_strict(meeting) do
    Orchestrator.cancel_reminder_notifications(meeting)
  end

  defp cancel_reminders(meeting) do
    case Orchestrator.cancel_reminder_notifications(meeting) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to cancel reminder jobs",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        :ok
    end
  end
end
