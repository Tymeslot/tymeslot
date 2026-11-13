defmodule Tymeslot.Notifications.Email.MeetingEmails do
  @moduledoc """
  Handles meeting-related email actions: confirmations, cancellations and
  reminders. Reschedule requests are `RescheduleRequestEmails`'.
  """

  require Logger

  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.EmailSending
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ReminderEntry
  alias Tymeslot.MeetingTypes.Reminders
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.GroupMeetingEmails
  alias Tymeslot.Notifications.Email.GuestEmails
  alias Tymeslot.Notifications.Email.ParticipantLegs
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Workers.DeliveryClaims

  # The meeting is gone, started, cancelled or moved since the email was
  # scheduled.
  @meeting_started "Meeting already started"
  @meeting_cancelled "Meeting cancelled"
  @meeting_not_cancelled "Meeting not cancelled"
  @meeting_gone "Meeting not found"
  @reminder_overtaken "Reminder was for a time the meeting has moved from"

  @doc """
  Whether `reason`, from a discard this module returned, is an expected end
  of the email job rather than a fault
  (see `Tymeslot.Infrastructure.ExpectedJobOutcome`).
  """
  @spec expected_discard?(term()) :: boolean()
  def expected_discard?(reason),
    do:
      reason in [
        @meeting_started,
        @meeting_cancelled,
        @meeting_not_cancelled,
        @meeting_gone,
        @reminder_overtaken
      ]

  @spec handle_confirmation_emails(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_confirmation_emails(%{"meeting_id" => meeting_id}) do
    with_meeting(meeting_id, "confirmation emails", &send_confirmation_emails/1)
  end

  @spec handle_reminder_emails(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_reminder_emails(%{"meeting_id" => meeting_id} = args) do
    with_meeting(meeting_id, "reminder emails", fn meeting ->
      cond do
        # A void slot (cancelled, or an organizer reschedule request pending)
        # means the original time is no longer valid — reminding anyone of it
        # would contradict the cancellation/reschedule-request email. Pending
        # reminder jobs are deleted when the slot is voided; this guards any
        # job already in flight at that moment.
        MeetingState.slot_void?(meeting) ->
          Logger.info("Skipping reminder emails for inactive meeting",
            meeting_id: meeting_id,
            status: meeting.status
          )

          {:discard, "Meeting #{meeting.status}"}

        # A job snoozed past an outage (open mail breaker) can wake up after
        # the meeting has already started — the reminder copy is worded as
        # if the meeting is still ahead ("in 30 minutes"), so sending it late
        # would be actively misleading rather than just unnecessary.
        meeting_started?(meeting) ->
          Logger.info("Skipping reminder emails - meeting already started",
            meeting_id: meeting_id,
            start_time: meeting.start_time
          )

          {:discard, @meeting_started}

        # A reminder pinned to a time the meeting has since moved from: the
        # move pinned a new one. Discarded before anything is read or marked,
        # so it neither sends a second reminder nor marks the new one sent.
        # A job queued before the pin was carried has none, and goes ahead.
        moved_since_pinned?(meeting, args["start_time"]) ->
          Logger.info("Skipping reminder emails pinned to an earlier time",
            meeting_id: meeting_id
          )

          {:discard, @reminder_overtaken}

        true ->
          # Normalised once, so the sent-mark is written as it is read.
          reminder_value = Reminders.parse_reminder_value(Map.get(args, "reminder_value", 30))

          reminder_unit =
            Reminders.normalize_reminder_unit(Map.get(args, "reminder_unit", "minutes"))

          if reminder_already_sent?(meeting, reminder_value, reminder_unit) do
            Logger.info("Primary reminder emails already sent; checking pending guests",
              meeting_id: meeting_id
            )

            # Primary stamps do not settle the guests' copies. This query
            # also recovers a custom send after settings or feature rollback.
            remind_guests(meeting, reminder_value, reminder_unit)
          else
            send_reminder_emails(meeting, reminder_value, reminder_unit)
          end
      end
    end)
  end

  @spec handle_cancellation_emails(%{String.t() => term()}, DeliveryClaims.job_id()) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_cancellation_emails(%{"meeting_id" => meeting_id}, job_id) do
    with_meeting(meeting_id, "cancellation emails", fn meeting ->
      if meeting.status == :cancelled do
        send_cancellation_emails_for_meeting(meeting, job_id)
      else
        Logger.info("Skipping cancellation emails - meeting is not cancelled",
          meeting_id: meeting_id,
          status: meeting.status
        )

        {:discard, @meeting_not_cancelled}
      end
    end)
  end

  @doc """
  Fetches the meeting and runs `fun` with it, or discards the job with a
  consistent log line when the meeting no longer exists. `action` names the
  email action for the warning (e.g. "confirmation emails").

  With user SMTP enabled, resolves the organizer's non-secret sending context
  once for this execution. Recipient overlays and email builders carry that
  context unchanged, so editing settings between copies cannot change their
  From identity within one run. The context is virtual and never queued.

  Public so the per-seat handlers (`SeatJobs`) and
  `BookingApprovalEmails` share this instead of carrying their own copy — the
  meeting-lookup contract is identical for all of them, only what runs on
  success differs.
  """
  @spec with_meeting(term(), String.t(), (MeetingSchema.t() -> term())) :: term()
  def with_meeting(meeting_id, action, fun) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        with_sender(meeting, fun)

      {:error, :not_found} ->
        Logger.warning("Attempted to send email for non-existent meeting",
          email_action: action,
          meeting_id: meeting_id
        )

        {:discard, @meeting_gone}
    end
  end

  defp with_sender(meeting, fun) do
    if EmailSending.deployment_enabled?() do
      case EmailSending.resolve_booking_sender(meeting) do
        {:ok, sender} -> fun.(%{meeting | email_sender: sender})
        {:error, :owner_not_found} -> {:discard, @meeting_gone}
        {:error, _reason} = error -> error
      end
    else
      # Preserve the original platform-only payloads for deployments that have
      # not opted in, including consumers supplying their own EmailService.
      fun.(meeting)
    end
  end

  # Unlike confirmations and reminders, a cancellation has no per-recipient
  # sent flag on the meeting, so what stops a rescued job re-sending it is a
  # claim on the job itself (`DeliveryClaims`): one for the organiser's copy,
  # one for the attendee's (`ParticipantLegs`) and one for each guest. So the
  # guests are told on this run whatever became of the participants' copies,
  # and a retry writes only to whoever was missed. On a group meeting one
  # claim covers the per-seat fan-out instead, which is itself safe to repeat
  # (see `GroupMeetingEmails`).
  defp send_cancellation_emails_for_meeting(meeting, job_id) do
    appointment_details = AppointmentBuilder.from_meeting(meeting)
    Logger.info("Sending cancellation emails", meeting_id: meeting.id)

    participants = send_participant_cancellations(meeting, appointment_details, job_id)

    guests =
      GuestNotifications.notify_cancelled(
        meeting,
        appointment_details,
        &DeliveryClaims.once(job_id, &1, &2)
      )

    # A failure that a retry can fix outweighs a rejected address, so a
    # suppressed attendee never stops a guest's retry.
    DeliveryOutcome.combine("cancellation", [meeting_id: meeting.id], [participants, guests])
  end

  defp send_participant_cancellations(meeting, appointment_details, job_id) do
    if Meetings.group?(meeting) do
      DeliveryClaims.once(job_id, "cancellation:participants", fn ->
        # `group?/1` is capacity-based, not "has live participants": a meeting
        # emptied by every participant leaving is still a group meeting. Each
        # of them was told when they left, and so was the organiser: the last
        # leaver's seat email (or the last mover's) says the slot is now
        # empty and free. A second, meeting-level email here would only
        # repeat that with nobody to name, so the emptied meeting sends
        # nothing more.
        case Meetings.recipients(meeting) do
          [] -> :ok
          participants -> GroupMeetingEmails.send_group_cancellation_emails(meeting, participants)
        end
      end)
    else
      service = Config.email_service_module()

      ParticipantLegs.deliver(
        job_id,
        "cancellation",
        meeting.id,
        fn ->
          service.send_cancellation_email_to_organizer(
            appointment_details.organizer_email,
            AppointmentBuilder.organizer_copy(appointment_details, meeting)
          )
        end,
        fn ->
          if booker?(meeting),
            do:
              service.send_cancellation_email_to_attendee(
                appointment_details.attendee_email,
                appointment_details
              ),
            else: {:ok, :skipped}
        end
      )
    end
  end

  # A meeting the host manages (confirmed from a poll) has no booker: the
  # person in its attendee fields is a guest, invited, reminded and told of
  # changes with the other guests, so the booking emails with their
  # reschedule and cancel links are never sent to them.
  defp booker?(meeting), do: not HostManaged.managed?(meeting)

  defp send_confirmation_emails(meeting) do
    if meeting.organizer_email_sent && meeting.attendee_email_sent do
      Logger.info("Confirmation emails already sent for meeting",
        meeting_id: meeting.id,
        organizer_sent: meeting.organizer_email_sent,
        attendee_sent: meeting.attendee_email_sent
      )

      # The participants' flags say nothing about the guests: each guest is
      # stamped on its own, so a retry that finds both participants already
      # stamped still has to invite whoever the previous attempt missed.
      GuestEmails.invite_missed(meeting)
    else
      Logger.info("Sending confirmation emails", meeting_id: meeting.id)

      appointment_details = AppointmentBuilder.from_meeting(meeting)

      need_organizer? = !meeting.organizer_email_sent
      need_attendee? = !meeting.attendee_email_sent and booker?(meeting)

      # The join link itself is a credential for link-based providers, so only
      # whether there is one is logged; `has_meeting_url` is what the branch
      # below turns on, and `meeting_id` on the line above correlates the two.
      Logger.debug("Appointment details for email",
        has_meeting_url: !is_nil(appointment_details.meeting_url),
        need_organizer: need_organizer?,
        need_attendee: need_attendee?
      )

      email_service = Config.email_service_module()

      organizer_result =
        if need_organizer? do
          with {:ok, _result} <-
                 email_service.send_appointment_confirmation_to_organizer(
                   appointment_details.organizer_email,
                   AppointmentBuilder.organizer_copy(appointment_details, meeting)
                 ),
               {:ok, _meeting} <- MeetingDeliveryQueries.mark_email_sent(meeting, :organizer) do
            {:ok, :sent}
          else
            {:error, reason} ->
              Logger.error("Organizer confirmation step failed",
                meeting_id: meeting.id,
                error: LogFormat.reason(reason)
              )

              {:error, reason}
          end
        else
          {:ok, :skipped}
        end

      attendee_result =
        if need_attendee? do
          with {:ok, _result} <-
                 email_service.send_appointment_confirmation_to_attendee(
                   appointment_details.attendee_email,
                   appointment_details
                 ),
               {:ok, _meeting} <- MeetingDeliveryQueries.mark_email_sent(meeting, :attendee) do
            {:ok, :sent}
          else
            {:error, reason} ->
              Logger.error("Attendee confirmation step failed",
                meeting_id: meeting.id,
                error: LogFormat.reason(reason)
              )

              {:error, reason}
          end
        else
          {:ok, :skipped}
        end

      # Guest confirmations are sent alongside the attendee email, but not
      # gated on it: a retry whose previous attempt stamped the attendee and
      # then failed part-way through the guests must still reach the rest.
      # Each guest is stamped with `confirmation_sent_at` after a successful
      # send, so only unsent guests are ever re-attempted. Custom SMTP failures
      # keep the job retryable after the participants' successes are recorded.
      guests =
        meeting.id
        |> GuestQueries.list_unsent_for_meeting()
        |> GuestEmails.send_confirmations(meeting, appointment_details, email_service)

      participants =
        process_email_results(meeting, organizer_result, attendee_result, :confirmation)

      DeliveryOutcome.combine("confirmation", [meeting_id: meeting.id], [participants, guests])
    end
  end

  # Group reminders are dispatched (one per-seat job per live participant,
  # plus the organiser reminder sent inline) rather than sent inline here, so
  # there is no per-recipient success/failure pair to feed
  # `process_email_results/4`. `reminders_sent` is instead marked as soon as
  # dispatch succeeds — actual per-recipient delivery is now Oban's job to
  # retry, not this job's. The live participants' guests are reminded inline,
  # as on a solo meeting, each stamped per offset so a retry skips them.
  defp send_reminder_emails(meeting, reminder_value, reminder_unit) do
    Logger.info("Sending reminder emails", meeting_id: meeting.id)

    if Meetings.group?(meeting) do
      participants = Meetings.recipients(meeting)

      case GroupMeetingEmails.send_group_reminder_emails(
             meeting,
             participants,
             reminder_value,
             reminder_unit
           ) do
        :ok ->
          guests = remind_guests(meeting, reminder_value, reminder_unit)

          with :ok <-
                 update_email_sent_flags(
                   meeting,
                   {:reminder, reminder_value, reminder_unit},
                   true,
                   true
                 ) do
            Logger.info("Reminder emails dispatched",
              meeting_id: meeting.id,
              reminder_value: reminder_value,
              reminder_unit: reminder_unit,
              participant_count: length(participants)
            )

            guests
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      send_solo_reminder_emails(meeting, reminder_value, reminder_unit)
    end
  end

  defp remind_guests(meeting, reminder_value, reminder_unit) do
    appointment_details =
      AppointmentBuilder.from_meeting(meeting, %{value: reminder_value, unit: reminder_unit})

    GuestEmails.send_reminders(meeting, appointment_details, reminder_value, reminder_unit)
  end

  # Sends only to the recipient(s) not yet recorded as sent for this specific
  # reminder config. A meeting can be re-enqueued after a partial send (e.g.
  # the organizer succeeded and the attendee hit an open circuit breaker);
  # without this, a retry would re-email the recipient who already got it.
  defp send_solo_reminder_emails(meeting, reminder_value, reminder_unit) do
    status = reminder_sent_status(meeting, reminder_value, reminder_unit)
    need_organizer? = !status.organizer
    need_attendee? = !status.attendee and booker?(meeting)

    appointment_details =
      AppointmentBuilder.from_meeting(meeting, %{value: reminder_value, unit: reminder_unit})

    email_service = Config.email_service_module()

    organizer_result =
      if need_organizer? do
        email_service.send_appointment_reminder_to_organizer(
          appointment_details.organizer_email,
          AppointmentBuilder.organizer_copy(appointment_details, meeting)
        )
      else
        {:ok, :skipped}
      end

    attendee_result =
      if need_attendee? do
        email_service.send_appointment_reminder_to_attendee(
          appointment_details.attendee_email,
          appointment_details
        )
      else
        {:ok, :skipped}
      end

    # Guests are reminded from inside this function, so they inherit its
    # guards: a reminder for a meeting that has already started, or whose slot
    # was voided, never reaches a guest either. Each guest is stamped for this
    # specific offset, so a retry after a partial send re-emails only the
    # guests it has not reached. Custom SMTP failures keep only those guests
    # pending; the primary recipients' successful stamps are still persisted.
    guests =
      GuestEmails.send_reminders(meeting, appointment_details, reminder_value, reminder_unit)

    participants =
      process_email_results(
        meeting,
        organizer_result,
        attendee_result,
        {:reminder, reminder_value, reminder_unit}
      )

    DeliveryOutcome.combine("reminder", [meeting_id: meeting.id], [participants, guests])
  end

  # The per-recipient sent flags are recorded before the error is inspected,
  # not after: a partial send (e.g. organizer succeeds, attendee hits an open
  # circuit breaker) must be persisted even though the overall result is an
  # error the worker will retry. Otherwise a retry re-sends to the recipient
  # who already received it.
  #
  # A recipient permanently rejected by the provider is persisted as settled
  # too, even though nothing was actually delivered: no retry can ever reach
  # a dead address, so leaving its flag false would have the job keep
  # re-attempting that recipient on every retry of the other, still-live one.
  #
  # Confirmation flags are the exception: they are updated inline in
  # send_confirmation_emails/1 as each email succeeds, so
  # update_email_sent_flags/4 no-ops for that type below.
  defp process_email_results(meeting, organizer_result, attendee_result, email_type) do
    organizer_delivered = match?({:ok, _result}, organizer_result)
    attendee_delivered = match?({:ok, _result}, attendee_result)
    organizer_settled = organizer_delivered or terminal_failure?(organizer_result)
    attendee_settled = attendee_delivered or terminal_failure?(attendee_result)

    case update_email_sent_flags(meeting, email_type, organizer_settled, attendee_settled) do
      :ok ->
        case check_email_errors(organizer_result, attendee_result) do
          nil ->
            log_email_results(meeting, email_type, organizer_delivered, attendee_delivered)

            if organizer_delivered && attendee_delivered do
              :ok
            else
              {:error, "Failed to send all emails"}
            end

          error ->
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp terminal_failure?({:error, {:recipient_rejected, _reason}}), do: true
  defp terminal_failure?(_other), do: false

  defp check_email_errors(organizer_result, attendee_result) do
    results = [organizer_result, attendee_result]

    cond do
      match?({:error, :rate_limited}, organizer_result) or
          match?({:error, :rate_limited}, attendee_result) ->
        {:error, :rate_limited}

      reason = DeliveryOutcome.first_actionable(results) ->
        {:error, reason}

      match?({:error, :invalid_email}, organizer_result) or
          match?({:error, :invalid_email}, attendee_result) ->
        {:error, :invalid_email}

      true ->
        case {organizer_result, attendee_result} do
          {{:error, reason}, {:error, reason}} when is_binary(reason) ->
            {:error, reason}

          _other ->
            nil
        end
    end
  end

  defp update_email_sent_flags(_meeting, :confirmation, _organizer_success, _attendee_success),
    do: :ok

  defp update_email_sent_flags(
         meeting,
         {:reminder, reminder_value, reminder_unit},
         organizer_success,
         attendee_success
       ) do
    if organizer_success || attendee_success do
      case MeetingDeliveryQueries.upsert_reminder_sent(meeting, %{
             value: reminder_value,
             unit: reminder_unit,
             organizer_sent: organizer_success,
             attendee_sent: attendee_success
           }) do
        {:ok, _updated_meeting} ->
          :ok

        {:error, reason} ->
          Logger.error("Failed to track reminder as sent",
            meeting_id: meeting.id,
            reminder_value: reminder_value,
            reminder_unit: reminder_unit,
            error: LogFormat.reason(reason)
          )

          {:error, "Failed to track reminder: #{inspect(reason)}"}
      end
    else
      :ok
    end
  end

  defp log_email_results(meeting, {:reminder, val, unit}, organizer_success, attendee_success) do
    metadata = [
      reminder_value: val,
      reminder_unit: unit,
      meeting_id: meeting.id,
      organizer_sent: organizer_success,
      attendee_sent: attendee_success
    ]

    if organizer_success != attendee_success do
      Logger.warning(
        "Partial reminder delivery — one recipient did not receive the email",
        metadata
      )
    else
      Logger.info("Reminder emails sent", metadata)
    end
  end

  defp log_email_results(meeting, email_type, organizer_success, attendee_success) do
    Logger.info("Emails sent",
      email_type: email_type,
      meeting_id: meeting.id,
      organizer_sent: organizer_success,
      attendee_sent: attendee_success
    )
  end

  defp moved_since_pinned?(_meeting, nil), do: false

  defp moved_since_pinned?(meeting, pinned) when is_binary(pinned) do
    case DateTime.from_iso8601(pinned) do
      {:ok, pinned_start, _offset} ->
        DateTime.compare(
          DateTime.truncate(pinned_start, :second),
          DateTime.truncate(meeting.start_time, :second)
        ) != :eq

      {:error, _reason} ->
        false
    end
  end

  defp meeting_started?(meeting) do
    DateTime.compare(meeting.start_time, DateTime.utc_now()) != :gt
  end

  defp reminder_already_sent?(meeting, reminder_value, reminder_unit) do
    status = reminder_sent_status(meeting, reminder_value, reminder_unit)
    status.organizer and status.attendee
  end

  # Per-recipient delivery state for one reminder config (`ReminderEntry`):
  # no entry means neither recipient has been sent to; an entry from before
  # per-recipient tracking reads as sent to both.
  defp reminder_sent_status(meeting, reminder_value, reminder_unit) do
    ReminderEntry.status(
      meeting.reminders_sent,
      Reminders.parse_reminder_value(reminder_value),
      Reminders.normalize_reminder_unit(reminder_unit)
    )
  end
end
