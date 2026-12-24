defmodule Tymeslot.Notifications.Email.SeatEmails do
  @moduledoc """
  The emails for one seat's own lifecycle on a group meeting: booked,
  cancelled by its participant, and moved to another time. (A participant's
  copy of a whole-meeting event, a reminder or the host's cancellation, is
  `Tymeslot.Notifications.Email.GroupMeetingEmails`.)

  Each job sends to more than one recipient: the participant, the organiser,
  and the participant's guests. Every delivery is recorded as it succeeds, so
  a retry sends only what has not gone out and the job keeps retrying until
  everything has:

    * a confirmation and a move stamp the seat's `confirmation_sent_at`
      (the participant) and `organizer_notified_at` (the organiser), as a
      solo booking stamps its `*_email_sent` flags. A move is a fresh seat
      row, so its stamps start empty;
    * a cancellation claims each send on the job (`DeliveryClaims`), since the
      seat's stamps were spent on its confirmation;
    * a guest's invitation (a confirmation, or the new seat of a move) is
      stamped on the guest; platform failures are best effort, while custom
      SMTP failures keep the job pending for the missed guests;
    * a guest's cancellation (a cancellation, or the old seat of a move) is
      claimed on the job like the two above, and one that fails fails the
      job, so the retry writes only to the guests not yet told.

  Each seat is its own calendar entry for its participant and their guests
  (`Tymeslot.Meetings.ParticipantSchema.calendar_uid/1`): the confirmation
  invites to it, a cancellation cancels it one revision up, and a move
  cancels the old seat's entry and invites to the new one's. The organiser's
  emails carry no calendar file at all: their calendar holds the slot as one
  provider event Tymeslot keeps up to date itself, and the solo organiser
  emails leave the file off for the same reason (an invitation-processing
  mail server would import it as a second event).
  """

  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.GuestEmails
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.Email.SeatJobs
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Notifications.Relevance

  @behaviour Handler

  @move_over "Both times of the move are over"

  # Every other discard here is `SeatJobs`' or `MeetingEmails`', and theirs
  # to answer.
  @impl Handler
  def expected_discard?(reason), do: reason == @move_over

  @doc """
  A booked seat: the participant's confirmation, the organiser's "a spot was
  booked", and invitations for the participant's guests.
  """
  @spec handle_seat_confirmation_emails(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_confirmation_emails(%{
        "meeting_id" => meeting_id,
        "participant_id" => participant_id
      }) do
    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat confirmation emails",
      {:live_slot, :live},
      &send_confirmation/2
    )
  end

  @doc """
  The organiser's email that a group slot they were told had been cancelled
  is going ahead after all, brought back by this seat
  (`Tymeslot.Bookings.SlotActivation`). It goes to the organiser alone: the
  seat's participant and guests hear of their booking through its own
  confirmation, or its move.

  A seat that has left again by the time this runs is skipped, as is a slot
  cancelled meanwhile: the organiser's email about that leaving is the news.
  """
  @spec handle_seat_slot_revived_email(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_slot_revived_email(%{
        "meeting_id" => meeting_id,
        "participant_id" => participant_id
      }) do
    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat slot revived email",
      {:live_slot, :live},
      &send_slot_revived/2
    )
  end

  @doc """
  A seat its participant cancelled: their cancellation, the organiser's "a
  participant cancelled their spot", and cancellations for the participant's
  guests.

  `slot_freed` marks the last seat, whose leaving cancelled the meeting: the
  organiser's email then says the slot is now empty and free. It is the
  organiser's only email about it; the emptied meeting's own cancellation
  sends them nothing. `slot_held` marks the last confirmed seat beside seats
  still awaiting verification: the meeting is off for the organiser just the
  same, but its time is not free, and the email does not say it is.
  `organizer_told` marks a seat leaving a slot another leaver had held
  already: that leaver's email told the organiser the meeting is off, so
  this job sends them nothing.
  """
  @spec handle_seat_cancellation_emails(%{String.t() => term()}, DeliveryClaims.job_id()) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_cancellation_emails(
        %{"meeting_id" => meeting_id, "participant_id" => participant_id} = args,
        job_id
      ) do
    slot =
      args["slot_freed"]
      |> slot_flags(args["slot_held"])
      |> Map.put(:organizer_told, args["organizer_told"] == true)

    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat cancellation emails",
      {:cancellation_due, :cancelled},
      &send_cancellation(&1, &2, slot, job_id)
    )
  end

  @doc """
  A seat moved to another time: the participant's confirmation of the new
  seat with a cancellation of the old one attached, the organiser's "a
  participant moved their spot", a cancellation of the old seat for the
  participant's guests and an invitation to the new one.

  `participant_id` is the seat at its new time, `old_participant_id` the
  cancelled seat it moved from, and `old_slot_freed` says the move emptied,
  and so cancelled, the old meeting (the organiser's email then says so),
  `old_slot_held` that held seats still occupy its time, as `slot_held` does
  for `handle_seat_cancellation_emails/2`.

  The old seat's cancellation is owed whatever has become of the new seat:
  its calendar entry is still in the participant's and their guests'
  calendars. So when the new seat is already gone by the time this runs
  (cancelled, or its meeting cancelled) the job still cancels the old entry
  for the participant and their guests, and only the new seat's invitations
  are skipped. A new seat whose meeting is over is skipped alike, and an old
  one once its cancellation is no longer news
  (`Tymeslot.Notifications.Relevance.cancellation/1`); with both times past the
  job sends nothing.

  The old seat carries the execution's same sending context. When one is
  present, both slots must belong to its owner before any copy is sent.
  """
  @spec handle_seat_reschedule_emails(%{String.t() => term()}, DeliveryClaims.job_id()) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_seat_reschedule_emails(
        %{
          "meeting_id" => meeting_id,
          "participant_id" => participant_id,
          "old_participant_id" => old_participant_id
        } = args,
        job_id
      ) do
    old_slot = slot_flags(args["old_slot_freed"], args["old_slot_held"])

    SeatJobs.with_seat(
      meeting_id,
      participant_id,
      "seat reschedule emails",
      {:any, :any},
      fn meeting, participant ->
        with {:ok, old} <- old_seat(old_participant_id, meeting) do
          if over?(meeting) and not cancellation_due?(old),
            do: {:discard, @move_over},
            else: send_reschedule(meeting, participant, old, old_slot, job_id)
        end
      end
    )
  end

  defp over?(meeting), do: not Relevance.relevant?(Relevance.meeting_end(meeting))

  defp cancellation_due?(nil), do: false

  defp cancellation_due?(%{meeting: old_meeting}),
    do: Relevance.relevant?(Relevance.cancellation(old_meeting))

  # The payload's view of a job's slot arguments. A slot held again was
  # emptied of confirmed seats too, so it reads as freed wherever that only
  # means "nobody is left to go ahead" (the seat counts, the leaver's own
  # email). A job queued without `slot_held` reads it as false.
  defp slot_flags(freed, held), do: %{freed: freed == true, held: freed == true and held == true}

  defp send_confirmation(meeting, participant) do
    recipient = Recipient.from_participant(participant)
    details = AppointmentBuilder.from_meeting(meeting, recipient, nil)
    email_service = Config.email_service_module()

    attendee_result =
      unless_stamped(participant, :confirmation_sent_at, fn ->
        email_service.send_appointment_confirmation_to_attendee(recipient.email, details)
      end)

    organizer_result =
      unless_stamped(participant, :organizer_notified_at, fn ->
        email_service.send_seat_update_to_organizer(
          :booked,
          meeting.organizer_email,
          AppointmentBuilder.for_organizer_of_seat(meeting, recipient)
        )
      end)

    guests_result = invite_guests(meeting, participant, details, email_service)

    DeliveryOutcome.from_results(
      "seat confirmation",
      [meeting_id: meeting.id, participant_id: participant.id],
      [organizer_result, attendee_result, guests_result]
    )
  end

  defp send_slot_revived(meeting, participant) do
    details =
      AppointmentBuilder.for_organizer_of_seat(meeting, Recipient.from_participant(participant))

    :revived
    |> Config.email_service_module().send_seat_update_to_organizer(
      meeting.organizer_email,
      details
    )
    |> SeatJobs.send_result("slot revived",
      meeting_id: meeting.id,
      participant_id: participant.id
    )
  end

  # The participant's payload is built from their cancelled row, whose
  # `ical_sequence` already records the cancellation's revision; the payload
  # carries the invitation's (see `ParticipantSchema.invitation_sequence/1`)
  # and the cancellation template stamps its file one above it, on the seat's
  # own UID. Their guests share that entry, so they get the same.
  #
  # The participant's own copy is marked `:seat_given_up`: they gave up their
  # spot themselves, which the cancellation template words as such rather
  # than as the host's apology; `slot_freed` says nobody is left, so it does
  # not tell them the meeting goes ahead for the others.
  defp send_cancellation(meeting, participant, slot, job_id) do
    recipient = Recipient.from_participant(participant)
    details = AppointmentBuilder.from_meeting(meeting, recipient, nil)
    email_service = Config.email_service_module()

    attendee_result =
      DeliveryClaims.once(job_id, "seat_cancellation:participant", fn ->
        email_service.send_cancellation_email_to_attendee(
          recipient.email,
          Map.merge(details, %{seat_given_up: true, slot_freed: slot.freed})
        )
      end)

    organizer_result =
      if slot.organizer_told,
        do: :ok,
        else:
          DeliveryClaims.once(job_id, "seat_cancellation:organizer", fn ->
            email_service.send_seat_update_to_organizer(
              :cancelled,
              meeting.organizer_email,
              meeting
              |> AppointmentBuilder.for_organizer_of_seat(recipient)
              |> Map.merge(%{slot_freed: slot.freed, slot_held: slot.held})
            )
          end)

    guests_result =
      GuestNotifications.notify_seat_cancelled(
        meeting,
        GuestQueries.list_for_participant(participant.id),
        details,
        &DeliveryClaims.once(job_id, &1, &2)
      )

    # Each guest's send is claimed on the job, like the two above, so a
    # retry for a missed guest writes only to the guests not yet told.
    DeliveryOutcome.from_results(
      "seat cancellation",
      [meeting_id: meeting.id, participant_id: participant.id],
      [organizer_result, attendee_result, guests_result]
    )
  end

  # The organiser is told of the move either way: it happened, and if the new
  # seat has gone since, its own cancellation email tells them that too.
  defp send_reschedule(meeting, participant, old_seat, old_slot, job_id) do
    recipient = Recipient.from_participant(participant)
    details = AppointmentBuilder.from_meeting(meeting, recipient, nil)
    email_service = Config.email_service_module()

    new_seat_live? =
      ParticipantSchema.live?(participant) and not MeetingState.slot_void?(meeting) and
        not over?(meeting)

    attendee_result =
      unless_stamped(participant, :confirmation_sent_at, fn ->
        send_moved_seat_to_participant(
          email_service,
          recipient.email,
          details,
          old_seat,
          new_seat_live?
        )
      end)

    organizer_result =
      unless_stamped(participant, :organizer_notified_at, fn ->
        email_service.send_seat_update_to_organizer(
          :moved,
          meeting.organizer_email,
          meeting
          |> AppointmentBuilder.for_organizer_of_seat(recipient)
          |> put_original_time(old_seat)
          |> Map.merge(%{old_slot_freed: old_slot.freed, old_slot_held: old_slot.held})
        )
      end)

    old_guests_result =
      if cancellation_due?(old_seat), do: cancel_old_guests(old_seat, job_id), else: :ok

    new_guests_result =
      if new_seat_live?,
        do: invite_guests(meeting, participant, details, email_service),
        else: :ok

    DeliveryOutcome.from_results(
      "seat reschedule",
      [meeting_id: meeting.id, participant_id: participant.id],
      [organizer_result, attendee_result, old_guests_result, new_guests_result]
    )
  end

  # The seat a move left, with its own payload: the old slot's time and the
  # old seat's calendar entry. `nil` when either row has since gone (data
  # retention), in which case the move is announced without cancelling an
  # entry nothing can name any more. Reuse this execution's sender without
  # re-resolving settings, but only across slots owned by the same organizer.
  defp old_seat(old_participant_id, current_meeting) do
    with {:ok, participant} <- ParticipantQueries.get(old_participant_id),
         {:ok, meeting} <- MeetingQueries.get_meeting(participant.meeting_id),
         {:ok, meeting} <- with_execution_sender(meeting, current_meeting.email_sender) do
      recipient = Recipient.from_participant(participant)

      {:ok,
       %{
         meeting: meeting,
         participant: participant,
         details: AppointmentBuilder.from_meeting(meeting, recipient, nil)
       }}
    else
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  defp with_execution_sender(meeting, nil), do: {:ok, meeting}

  defp with_execution_sender(
         %{organizer_user_id: owner_id} = meeting,
         %Sender{owner_id: owner_id} = sender
       ),
       do: {:ok, %{meeting | email_sender: sender}}

  defp with_execution_sender(_meeting, _sender), do: {:error, :invalid_sender}

  # The new seat still stands: its invitation, carrying the old seat's
  # cancellation as a second attachment (or alone, when the old seat can no
  # longer be named). The new seat has gone: only the old seat's
  # cancellation, if that is still news, since the new one's has been, or is
  # being, sent on its own.
  defp send_moved_seat_to_participant(email_service, email, details, nil, true),
    do: email_service.send_appointment_confirmation_to_attendee(email, details)

  defp send_moved_seat_to_participant(_email_service, _email, _details, nil, false),
    do: {:ok, :skipped}

  defp send_moved_seat_to_participant(
         email_service,
         email,
         _details,
         %{details: old} = seat,
         false
       ) do
    if cancellation_due?(seat),
      do: email_service.send_cancellation_email_to_attendee(email, old),
      else: {:ok, :skipped}
  end

  defp send_moved_seat_to_participant(email_service, email, details, %{details: old}, true) do
    old_event = %{
      uid: old.uid,
      ical_sequence: old.ical_sequence,
      start_time: old.start_time,
      start_time_attendee_tz: old.start_time_attendee_tz,
      end_time: old.end_time
    }

    email_service.send_seat_reschedule_to_participant(email, details, old_event)
  end

  defp put_original_time(details, nil), do: details

  defp put_original_time(details, %{details: old}),
    do: Map.put(details, :original_start_time_owner_tz, old.start_time_owner_tz)

  defp cancel_old_guests(%{meeting: meeting, participant: participant, details: details}, job_id) do
    GuestNotifications.notify_seat_cancelled(
      meeting,
      GuestQueries.list_for_participant(participant.id),
      details,
      &DeliveryClaims.once(job_id, &1, &2)
    )
  end

  # The participant's own guests not yet invited, from the participant's
  # payload: their language, their timezone, their seat's calendar entry.
  defp invite_guests(meeting, participant, details, email_service) do
    participant.id
    |> GuestQueries.list_unsent_for_participant()
    |> GuestEmails.send_confirmations(meeting, details, email_service)
  end

  # Sends unless this seat's `field` already records the send, and records it
  # once the send has succeeded, or once the provider has refused the address
  # outright, which no retry can change.
  defp unless_stamped(participant, field, send) do
    case Map.fetch!(participant, field) do
      %DateTime{} ->
        {:ok, :already_sent}

      nil ->
        result = send.()
        if settled?(result), do: stamp(participant, field)
        result
    end
  end

  defp stamp(participant, :confirmation_sent_at),
    do: ParticipantQueries.mark_confirmation_sent(participant)

  defp stamp(participant, :organizer_notified_at),
    do: ParticipantQueries.mark_organizer_notified(participant)

  defp settled?({:ok, _result}), do: true
  defp settled?({:error, {:recipient_rejected, _reason}}), do: true
  defp settled?(_result), do: false
end
