defmodule Tymeslot.Notifications.Email.GroupMeetingEmails do
  @moduledoc """
  Fan-out for a group meeting's meeting-level emails (the host's
  cancellation, the reminders, the host's reschedule request) and the
  per-seat jobs that fan-out dispatches.

  Solo meetings carry one attendee on the meeting row, so a single pair of
  organiser/attendee emails is enough. Group meetings carry one live
  `meeting_participants` row per booker, so every participant needs their
  own email. With `max_participants` in the hundreds, sending all of them
  inline from a single Oban job means one failed send discards the job and
  strands everyone after it, and a retry would duplicate the emails that
  already went out. Instead, the meeting-level job here is a dispatcher: it
  enqueues one independently-retryable per-seat job per participant (unique
  per seat and per logical email, see
  `Tymeslot.Emails.EmailScheduler.SeatScheduler.schedule_seat_email/6`)
  plus sends the single organiser email inline, and returns `:ok`. A failed
  organiser send retries the whole dispatch, which is safe because
  re-enqueuing an already-unique per-seat job is a no-op.

  A seat's own lifecycle (booked, cancelled, moved) is
  `Tymeslot.Notifications.Email.SeatEmails`; both re-check the seat
  when the job runs through `Tymeslot.Notifications.Email.SeatJobs`.

  The organiser's copies are built by
  `Tymeslot.Emails.AppointmentBuilder.for_organizer_of_group/2`: named after
  how many people are on the slot in the organiser's own language, with
  their links pointing at the dashboard rather than at the public booking
  links, which are refused for a group meeting.
  """

  require Logger

  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.Cancellation
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.Email.RescheduleRequestEmails
  alias Tymeslot.Notifications.Email.SeatJobs
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Notifications.Relevance
  alias Tymeslot.Utils.DateTimeUtils

  @behaviour Handler

  # Bounds how many per-seat `Oban.insert/1` calls `dispatch_seat_jobs/2` runs
  # concurrently. Sequential inserts for a meeting near `max_participants` (in
  # the hundreds) can outrun `EmailWorker`'s timeout (one send deadline per
  # possible send, `(max_guests + 3) x 20 s` by default), which discards rather
  # than retries, stranding every participant queued after the cut-off.
  # Bounded concurrency keeps the wall-clock time well inside that budget
  # without reaching for `Oban.insert_all/2`: only the paid Smart
  # Engine deduplicates a bulk insert, so on the engine this project runs, a
  # bulk insert would silently drop the per-seat uniqueness guarantee the
  # whole retry story depends on.
  @dispatch_max_concurrency 20
  @dispatch_task_timeout_ms 5_000

  @meeting_started "Meeting already started"

  @impl Handler
  def expected_discard?(reason), do: reason == @meeting_started

  @doc """
  One live participant's copy of a whole-meeting cancellation. Dispatched by
  `send_group_cancellation_emails/2` so a failure sending to one participant
  cannot block or discard the rest. Sent only while the meeting is indeed
  cancelled, and only to a participant who still held their seat (one who
  left was told when they did).
  """
  @spec handle_seat_meeting_cancellation_emails(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_meeting_cancellation_emails(%{
        "meeting_id" => meeting_id,
        "participant_id" => participant_id
      }) do
    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat meeting cancellation email",
      {:cancelled, :live},
      &send_seat_meeting_cancellation_email/2
    )
  end

  @doc """
  One live participant's reminder. Dispatched by
  `send_group_reminder_emails/4` so a failure sending to one participant
  cannot block or discard the rest.

  Guarded the same way as the solo reminder handler
  (`MeetingEmails.handle_reminder_emails/1`): a void slot or a meeting that
  has already started discards rather than sends a now-misleading reminder.
  The seat handler needs its own copy of that guard because
  `cancel_reminder_emails/1` only sweeps pending `send_reminder_emails` jobs,
  not the `send_seat_reminder` jobs this dispatches: those can still be in
  flight when the meeting is cancelled or voided, or the seat cancelled.
  """
  @spec handle_seat_reminder_emails(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_reminder_emails(%{
        "meeting_id" => meeting_id,
        "participant_id" => participant_id,
        "reminder_value" => reminder_value,
        "reminder_unit" => reminder_unit
      }) do
    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat reminder email",
      {:live_slot, :live},
      fn meeting, participant ->
        if meeting_started?(meeting) do
          {:discard, @meeting_started}
        else
          send_seat_reminder_email(meeting, participant, reminder_value, reminder_unit)
        end
      end
    )
  end

  @doc """
  One live participant's reschedule request. Dispatched by
  `send_group_reschedule_requests/2` so a failure sending to one participant
  cannot block or discard the rest, and sent only while the request can
  still be answered (`RescheduleRequestEmails.check_answerable/1`).
  """
  @spec handle_seat_reschedule_request(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_reschedule_request(%{
        "meeting_id" => meeting_id,
        "participant_id" => participant_id
      }) do
    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat reschedule request",
      {:not_cancelled, :live},
      fn meeting, participant ->
        with :ok <- RescheduleRequestEmails.check_answerable(meeting),
             do: send_seat_reschedule_request(meeting, participant)
      end
    )
  end

  @doc """
  One live participant's notice that the host moved their planned session
  or changed its length (`Tymeslot.Meetings.SessionMove`): the reschedule
  email, or the new end time email when it still starts when it did, with an
  updated entry for their seat's calendar event, and the same for each of
  their guests. `"from"` and `"from_end"` are the previous start and end,
  which the email names; a job queued without an end tells only of a new
  start. Sent only while the session still holds and the seat is still theirs.
  """
  @spec handle_seat_session_moved(%{String.t() => term()}, DeliveryClaims.job_id()) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_session_moved(
        %{"meeting_id" => meeting_id, "participant_id" => participant_id, "from" => from} = args,
        job_id
      ) do
    previous = %{start_time: parse_instant(from), end_time: parse_instant(args["from_end"])}

    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat session moved email",
      {:live_slot, :live},
      &send_session_moved(&1, &2, previous, job_id)
    )
  end

  @doc """
  Dispatches one cancellation job per live participant plus one organiser
  email sent inline (there is only ever one organiser, so a job buys it no
  independent retry benefit).

  `seat_refund` is what the host's cancellation did with the money of the
  seats that were paid for (`Tymeslot.Meetings.Cancellation.seat_refund/0`,
  fixed when it settled them), or `nil` when no seat was paid: the
  organiser's copy says so, and only the organiser's. A participant is never
  told of a refund, which the host may yet decline.
  """
  @spec send_group_cancellation_emails(
          MeetingSchema.t(),
          [Recipient.t()],
          Cancellation.seat_refund() | nil
        ) :: :ok | {:error, term()}
  def send_group_cancellation_emails(meeting, participants, seat_refund) do
    with :ok <-
           dispatch_seat_jobs(participants, fn recipient ->
             EmailScheduler.schedule_seat_meeting_cancellation_email(
               meeting.id,
               recipient.participant_id
             )
           end) do
      organizer_details =
        meeting
        |> AppointmentBuilder.for_organizer_of_group()
        |> Map.put(:seat_money, seat_refund)

      meeting.organizer_email
      |> Config.email_service_module().send_cancellation_email_to_organizer(organizer_details)
      |> organizer_result("cancellation", meeting)
    end
  end

  @doc """
  Dispatches one reminder job per live participant plus one organiser
  reminder sent inline. A session the host planned that nobody has signed
  up for has no one to remind, so it sends nothing: the host heard about it
  when registration closed.
  """
  @spec send_group_reminder_emails(MeetingSchema.t(), [Recipient.t()], pos_integer(), String.t()) ::
          :ok | {:error, term()}
  def send_group_reminder_emails(%MeetingSchema{planned: true}, [], _value, _unit), do: :ok

  def send_group_reminder_emails(meeting, participants, reminder_value, reminder_unit) do
    with :ok <-
           dispatch_seat_jobs(participants, fn recipient ->
             EmailScheduler.schedule_seat_reminder_email(
               meeting.id,
               recipient.participant_id,
               reminder_value,
               reminder_unit,
               Relevance.meeting_start(meeting)
             )
           end) do
      reminder = %{value: reminder_value, unit: reminder_unit}

      organizer_details = AppointmentBuilder.for_organizer_of_group(meeting, reminder)

      meeting.organizer_email
      |> Config.email_service_module().send_appointment_reminder_to_organizer(organizer_details)
      |> organizer_result("reminder", meeting)
    end
  end

  @doc """
  Dispatches one reschedule-request job per live participant. The host
  asking to move a group meeting voids the slot for everybody on it, so
  everybody has to hear about it; there is no organiser email in this flow,
  since the host is the one making the request.

  Each seat job is named by the request's `reschedule_requested_at`, so a
  re-run of this dispatch cannot email a participant twice, while a later
  request is a new email.
  """
  @spec send_group_reschedule_requests(MeetingSchema.t(), [Recipient.t()]) ::
          :ok | {:error, term()}
  def send_group_reschedule_requests(meeting, participants) do
    requested_at =
      case meeting.reschedule_requested_at do
        %DateTime{} = at -> DateTime.to_iso8601(at)
        nil -> nil
      end

    dispatch_seat_jobs(participants, fn recipient ->
      EmailScheduler.schedule_seat_reschedule_request(
        meeting.id,
        recipient.participant_id,
        requested_at
      )
    end)
  end

  defp send_seat_meeting_cancellation_email(meeting, participant) do
    recipient = Recipient.from_participant(participant)
    details = AppointmentBuilder.from_meeting(meeting, recipient, nil)

    recipient.email
    |> Config.email_service_module().send_cancellation_email_to_attendee(details)
    |> SeatJobs.send_result("cancellation", seat_metadata(meeting, participant))
  end

  # Rendered through the participant's own recipient overlay, so locale,
  # timezone and calendar entry are their own.
  defp send_seat_reminder_email(meeting, participant, reminder_value, reminder_unit) do
    recipient = Recipient.from_participant(participant)
    reminder = %{value: reminder_value, unit: reminder_unit}
    details = AppointmentBuilder.from_meeting(meeting, recipient, reminder)

    recipient.email
    |> Config.email_service_module().send_appointment_reminder_to_attendee(details)
    |> SeatJobs.send_result("reminder", seat_metadata(meeting, participant))
  end

  # Rendered through the participant's own recipient overlay, so the "pick a
  # new time" link moves their seat rather than the whole meeting.
  defp send_seat_reschedule_request(meeting, participant) do
    meeting
    |> Meetings.meeting_as_seen_by(Recipient.from_participant(participant))
    |> Config.email_service_module().send_reschedule_request()
    |> SeatJobs.send_result("reschedule request", seat_metadata(meeting, participant))
  end

  defp parse_instant(nil), do: nil

  defp parse_instant(iso8601) do
    {:ok, instant, _offset} = DateTime.from_iso8601(iso8601)
    instant
  end

  # Moves that fold into one pending notice can end where they began, and
  # then there is nothing to tell.
  defp send_session_moved(meeting, participant, previous, job_id) do
    cond do
      changed?(previous.start_time, meeting.start_time) ->
        send_session_change(:new_start, meeting, participant, previous, job_id)

      changed?(previous.end_time, meeting.end_time) ->
        send_session_change(:new_end, meeting, participant, previous, job_id)

      true ->
        :ok
    end
  end

  defp changed?(nil, _current), do: false
  defp changed?(previous, current), do: DateTime.compare(previous, current) != :eq

  defp send_session_change(change, meeting, participant, previous, job_id) do
    recipient = Recipient.from_participant(participant)

    details =
      meeting
      |> AppointmentBuilder.from_meeting(recipient, nil)
      |> put_previous_time(change, previous)

    {send_to_attendee, send_to_guest} = session_change_emails(change)
    metadata = seat_metadata(meeting, participant)

    # Claims name the time announced as well: a later move that folds into
    # this job after a copy went out (a partial send awaiting its retry) is
    # news that copy did not carry, so the retry sends it.
    claim = session_change_claim(previous, meeting)

    attendee =
      job_id
      |> DeliveryClaims.once("#{claim}:participant", fn ->
        send_to_attendee.(recipient.email, details)
      end)
      |> SeatJobs.send_result("session moved", metadata)

    guest_results =
      for guest <- GuestQueries.list_notified_for_participant(participant.id) do
        DeliveryClaims.once(job_id, "#{claim}:guest:#{guest.id}", fn ->
          send_to_guest.(guest.email, GuestNotifications.guest_details(details, guest))
        end)
      end

    guests = DeliveryOutcome.from_guest_results("session moved guest", metadata, guest_results)

    # Every copy is claimed as it goes out, so a retry writes only to whoever
    # was missed.
    DeliveryOutcome.combine("session moved", metadata, [attendee, guests])
  end

  defp put_previous_time(details, :new_start, previous) do
    Map.merge(details, %{
      original_start_time: previous.start_time,
      original_start_time_attendee_tz:
        DateTimeUtils.convert_to_timezone(previous.start_time, details.attendee_timezone)
    })
  end

  # The change reset the guests' answers, so their copy asks again.
  defp put_previous_time(details, :new_end, previous),
    do: Map.merge(details, %{original_end_time: previous.end_time, guests_answer_again: true})

  defp session_change_emails(change) do
    service = Config.email_service_module()

    case change do
      :new_start ->
        {&service.send_reschedule_email_to_attendee/2, &service.send_guest_reschedule/2}

      :new_end ->
        {&service.send_end_change_to_attendee/2, &service.send_guest_end_change/2}
    end
  end

  defp session_change_claim(previous, meeting) do
    claim =
      "session_moved:#{DateTime.to_iso8601(previous.start_time)}>#{DateTime.to_iso8601(meeting.start_time)}"

    if previous.end_time,
      do: "#{claim}/#{DateTime.to_iso8601(meeting.end_time)}",
      else: claim
  end

  defp seat_metadata(meeting, participant),
    do: [meeting_id: meeting.id, participant_id: participant.id]

  # Schedules `schedule_fun` for every participant, bounded to
  # `@dispatch_max_concurrency` concurrent inserts so a meeting with hundreds
  # of participants cannot run the sequential-insert wall-clock time past
  # `EmailWorker`'s timeout. Each per-seat job is unique per seat and per
  # logical email, so re-running this on retry after a downstream (e.g.
  # organiser-email) failure cannot duplicate a job that was already
  # enqueued. A task that times out is treated as a failure (not silently
  # dropped), so the whole dispatch retries rather than losing that
  # participant.
  defp dispatch_seat_jobs(participants, schedule_fun) do
    results =
      Tymeslot.TaskSupervisor
      |> Tasks.async_stream_nolink(participants, schedule_fun,
        max_concurrency: @dispatch_max_concurrency,
        timeout: @dispatch_task_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, reason} -> {:error, reason}
      end)

    if Enum.all?(results, &(&1 == :ok)) do
      :ok
    else
      {:error, "Failed to schedule one or more seat email jobs"}
    end
  end

  # An organiser address the provider refused outright is settled, as
  # `SeatEmails` settles it: no retry can deliver it, and the job has more to
  # do once this returns (the cancellation's guest notices run only after a
  # successful dispatch), so a rejection must not discard the job with them.
  # Any other failure preserves `:circuit_open` through
  # `DeliveryOutcome.from_error/2` rather than flattening it into a string, so
  # `EmailWorker` can snooze past a provider outage instead of burning
  # ordinary retries on it.
  defp organizer_result({:ok, _result}, _label, _meeting), do: :ok

  defp organizer_result({:error, {:recipient_rejected, reason}}, label, meeting) do
    Logger.warning("Organiser address rejected; not retrying the organiser email",
      meeting_id: meeting.id,
      label: label,
      reason: LogFormat.reason(reason)
    )

    :ok
  end

  defp organizer_result({:error, reason}, label, _meeting),
    do: DeliveryOutcome.from_error(reason, "Failed to send organiser #{label} email")

  defp meeting_started?(meeting) do
    DateTime.compare(meeting.start_time, DateTime.utc_now()) != :gt
  end
end
