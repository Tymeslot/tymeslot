defmodule Tymeslot.Emails.EmailService.CalendarEmails do
  @moduledoc "Calendar-related emails: sync errors, external booking changes, invitations, and reschedule requests, answered or lapsed."

  require Logger

  alias Tymeslot.Emails.BookingDelivery
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.HostClock

  alias Tymeslot.Emails.Templates.{
    CalendarChangeError,
    CalendarInvitation,
    CalendarSyncError,
    EventUpdateNotification,
    ExternalBookingChange,
    RescheduleRequest,
    RescheduleRequestLapsed,
    RescheduleRequestUnanswered
  }

  @doc """
  Sends a calendar sync error notification to the calendar owner.

  Sent from the email job `Tymeslot.Meetings.CalendarEventSync` schedules
  when a new booking's calendar event cannot be written: at once when the
  calendar declines it (`:refused`, which no retry changes), and otherwise
  once the create has spent its last attempt, including one given up on after
  waiting out an unreachable calendar. An unauthorised write sends the integration's
  reconnection notice instead. The operator is alerted when the job is
  scheduled, not here, so a retried send does not alert again.
  """
  @spec send_calendar_sync_error(map(), any()) :: {:ok, any()} | {:error, any()}
  def send_calendar_sync_error(meeting, error_reason) do
    Logger.info("Sending calendar sync error notification", meeting_id: meeting.id)

    meeting
    |> CalendarSyncError.render(error_reason)
    |> Delivery.deliver()
  end

  @doc """
  Tells the calendar owner that the event of a booking that changed
  (`:update`), or that no longer takes place (`:delete`), could not be brought
  up to date, and what to do by hand. Scheduled like
  `send_calendar_sync_error/2`, by `Tymeslot.Meetings.CalendarChangeFailure`.
  """
  @spec send_calendar_change_error(map(), CalendarChangeError.change(), any()) ::
          {:ok, any()} | {:error, any()}
  def send_calendar_change_error(meeting, change, error_reason) do
    Logger.info("Sending calendar change error notification",
      meeting_id: meeting.id,
      change: change
    )

    meeting
    |> CalendarChangeError.render(change, error_reason)
    |> Delivery.deliver()
  end

  @doc """
  Notifies an organizer that one of their meetings was changed in their external calendar.

  `discrepancy` is either `:deleted` (the event was removed from the external calendar)
  or `:modified` (the event was rescheduled in the external calendar).

  A calendar alert like `send_calendar_sync_error/2`, so it goes from the
  platform mailer and still arrives while the host's own server is failing.
  """
  @spec send_external_booking_change(map(), String.t(), ExternalBookingChange.discrepancy()) ::
          {:ok, any()} | {:error, any()}
  def send_external_booking_change(meeting, organizer_email, discrepancy) do
    Logger.info("Sending external booking change notification",
      meeting_id: meeting.id,
      organizer_email: organizer_email,
      discrepancy: discrepancy
    )

    owner_timezone = HostClock.timezone(meeting)

    result =
      Delivery.deliver(
        ExternalBookingChange.render(meeting, organizer_email, discrepancy, owner_timezone)
      )

    Logger.info("External booking change notification sent",
      sent: match?({:ok, _}, result),
      discrepancy: discrepancy
    )

    result
  end

  @doc """
  Tells an organiser that a meeting now ends where they moved its end in their
  own calendar, and who was emailed the new end. `notice` carries the end it
  had before (`:previous_end_time`), the names of the attendees reached
  (`:attendees`) and how many guests were (`:guests`). The summary uses the
  same booking sender as the attendee and guest notices.
  """
  @spec send_end_change_to_organizer(map(), String.t(), ExternalBookingChange.end_notice()) ::
          {:ok, any()} | {:error, any()}
  def send_end_change_to_organizer(meeting, organizer_email, notice) do
    Logger.info("Sending external end change notice", meeting_id: meeting.id)

    BookingDelivery.deliver(meeting, fn meeting ->
      ExternalBookingChange.render_end_followed(
        meeting,
        organizer_email,
        notice,
        HostClock.timezone(meeting)
      )
    end)
  end

  @doc """
  Sends a dashboard event invitation or cancellation using its organizer's sender.

  Trusted invitation details retain the organizer ID even after the event is
  removed. The actual organizer remains the reply and calendar identity.
  """
  @spec send_calendar_invitation(String.t(), map()) :: {:ok, any()} | {:error, any()}
  def send_calendar_invitation(attendee_email, invitation_details) do
    Logger.info("Sending calendar invitation")

    BookingDelivery.deliver(
      invitation_details,
      &CalendarInvitation.render(attendee_email, &1),
      recipient: :guest
    )
  end

  @doc """
  Sends an event update using the sender shared by its execution's recipient copies.

  The change summary and updated calendar entry retain the actual organizer.
  """
  @spec send_event_update_notification(String.t(), map()) :: {:ok, any()} | {:error, any()}
  def send_event_update_notification(attendee_email, update_details) do
    Logger.info("Sending event update notification")

    BookingDelivery.deliver(
      update_details,
      &EventUpdateNotification.render(attendee_email, &1),
      recipient: :guest
    )
  end

  @doc """
  Sends a reschedule request email.
  """
  @spec send_reschedule_request(map()) :: {:ok, any()} | {:error, any()}
  def send_reschedule_request(meeting) do
    Logger.info("Sending reschedule request", meeting_id: meeting.id)

    BookingDelivery.deliver(meeting, &RescheduleRequest.render/1)
  end

  @doc """
  Tells the host the attendee never answered their reschedule request, so the
  meeting has expired. `locale` is the host's.
  """
  @spec send_reschedule_request_unanswered(map(), String.t()) :: {:ok, any()} | {:error, any()}
  def send_reschedule_request_unanswered(meeting, locale),
    do: BookingDelivery.deliver(meeting, &RescheduleRequestUnanswered.render(&1, locale))

  @doc """
  Tells the attendee the host's request to pick a new time has lapsed, with
  the booking page to book again from.
  """
  @spec send_reschedule_request_lapsed(map()) :: {:ok, any()} | {:error, any()}
  def send_reschedule_request_lapsed(meeting),
    do: BookingDelivery.deliver(meeting, &RescheduleRequestLapsed.render/1)
end
