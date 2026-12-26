defmodule Tymeslot.Notifications.Email.RescheduleEmails do
  @moduledoc """
  Sends the notices for a booking that moved: to the organiser, the attendee
  and every guest, each with an updated calendar entry.

  Two moves end here (`Tymeslot.Notifications.Orchestrator` validates and
  enqueues both):

    * a reschedule, whose job carries the time it moved from (`"original"`),
      since the meeting row no longer has it, so the emails can show both;
    * a booking whose new time the host has just approved after a reschedule
      sent it back into the approval gate (no `"original"`): the time it
      moved from is gone by then, so these notices carry the new time alone.

  A notice also stands in for a confirmation that had not gone out when the
  booking moved: it says all the confirmation would, so scheduling it deletes
  one still waiting (`EmailScheduler.schedule_reschedule_emails/3`), and
  sending it records the booking as confirmed, so that none follows. It is then
  worth sending until the meeting ends, as a confirmation is: whoever has not
  heard of the booking at all can still join late. Any other notice is not
  sent once the meeting has started.

  Each copy is claimed on the job (`DeliveryClaims`), as for a cancellation:
  the organiser's and the attendee's (`ParticipantLegs`) and each guest's,
  so a rescued run repeats nothing already sent. Every copy is attempted on
  each run; a failed one retries the job, which then writes only to whoever
  was missed, and an open mail circuit snoozes it, as for every other
  booking email.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.Email.MeetingEmails
  alias Tymeslot.Notifications.Email.ParticipantLegs
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Notifications.Relevance

  @behaviour Handler

  # A notice overtaken by events since the move it announces. The cancelled
  # reason is the one `MeetingEmails` gives, the void-slot one the one
  # `SeatJobs` gives.
  @meeting_cancelled "Meeting cancelled"
  @meeting_closed "Meeting expired or completed"
  @slot_void "Meeting time no longer holds"
  @moved_again "Meeting moved again"
  @status_changed "Meeting status changed"
  @meeting_started "Meeting already started"

  @impl Handler
  def expected_discard?(reason),
    do:
      reason in [
        @meeting_cancelled,
        @meeting_closed,
        @slot_void,
        @moved_again,
        @status_changed,
        @meeting_started
      ]

  @doc """
  Sends the notices for the move the job announces, unless the booking has
  moved on since: cancelled, expired or completed, sent back for a new time,
  moved again (the later move's own job tells everyone the time it now has),
  approved or declined into another status, or already started (over, for a
  booking never confirmed). Each of those discards the job rather than sending
  times nobody should act on.
  """
  @spec handle_reschedule_emails(%{String.t() => term()}, DeliveryClaims.job_id()) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_reschedule_emails(%{"meeting_id" => meeting_id} = args, job_id) do
    MeetingEmails.with_meeting(meeting_id, "reschedule emails", fn meeting ->
      case overtaken(meeting, args) do
        nil ->
          send_reschedule_emails(meeting, args, job_id)

        reason ->
          Logger.info("Skipping reschedule emails overtaken by a later change",
            meeting_id: meeting_id,
            reason: reason
          )

          {:discard, reason}
      end
    end)
  end

  defp overtaken(meeting, args) do
    cond do
      MeetingState.cancelled?(meeting) -> @meeting_cancelled
      MeetingState.terminal?(meeting) -> @meeting_closed
      MeetingState.slot_void?(meeting) -> @slot_void
      moved_again?(meeting, args["rescheduled_to"]) -> @moved_again
      status_changed?(meeting, args["status"]) -> @status_changed
      not DateTime.after?(useful_until(meeting), Clock.utc_now()) -> @meeting_started
      true -> nil
    end
  end

  defp useful_until(meeting) do
    if confirmed_to_all?(meeting),
      do: Relevance.meeting_start(meeting),
      else: Relevance.meeting_end(meeting)
  end

  # The guests count too: a retry for a guest this job could not reach finds
  # the others told by its first run. A session of a series is confirmed by the
  # series' own email, which stamps nothing on the session.
  defp confirmed_to_all?(%{series_id: nil} = meeting) do
    meeting.organizer_email_sent and
      (meeting.attendee_email_sent or HostManaged.managed?(meeting)) and
      GuestQueries.list_unsent_for_meeting(meeting.id) == []
  end

  defp confirmed_to_all?(_series_session), do: true

  # Jobs enqueued before the move's time and status were carried have
  # neither, and are judged on the rest.
  defp moved_again?(_meeting, nil), do: false

  defp moved_again?(meeting, rescheduled_to),
    do: DateTime.compare(meeting.start_time, parse_datetime(rescheduled_to)) != :eq

  defp status_changed?(_meeting, nil), do: false
  defp status_changed?(meeting, status), do: Atom.to_string(meeting.status) != status

  # Each copy, the organiser's, the attendee's and each guest's, is claimed
  # for the job, so the guests are told on this run whatever became of the
  # participants' copies, and a retry writes only to whoever was missed.
  defp send_reschedule_emails(meeting, args, job_id) do
    original = Map.get(args, "original")
    # The same payload for any view of the meeting: a guest with a language
    # and timezone of their own is told in those.
    build = &(&1 |> content(original) |> Map.merge(moved_by_host(args)))
    content = build.(meeting)
    service = Config.email_service_module()

    participants =
      ParticipantLegs.deliver(
        job_id,
        "reschedule",
        meeting.id,
        fn -> organizer_copy(meeting, service, content) end,
        fn -> attendee_copy(meeting, service, content) end
      )

    once = &DeliveryClaims.once(job_id, &1, &2)

    guests =
      if original,
        do: GuestNotifications.notify_rescheduled(meeting, content, build, once),
        else: GuestNotifications.notify_reapproved(meeting, content, build, once)

    # Every copy was attempted; a failure that a retry can fix outweighs a
    # rejected address, so a suppressed attendee never stops a guest's retry.
    DeliveryOutcome.combine("reschedule", [meeting_id: meeting.id], [participants, guests])
  end

  defp organizer_copy(meeting, service, content) do
    content.organizer_email
    |> service.send_reschedule_email_to_organizer(
      AppointmentBuilder.organizer_copy(content, meeting)
    )
    |> tap(&mark_confirmed(meeting, :organizer, &1))
  end

  # A meeting the host manages (confirmed from a poll) has no booker: the
  # person in its attendee fields is a guest and hears of the move with the
  # other guests.
  defp attendee_copy(meeting, service, content) do
    if HostManaged.managed?(meeting),
      do: {:ok, :skipped},
      else:
        content.attendee_email
        |> service.send_reschedule_email_to_attendee(content)
        |> tap(&mark_confirmed(meeting, :attendee, &1))
  end

  defp mark_confirmed(meeting, recipient, {:ok, _result}),
    do: MeetingDeliveryQueries.mark_email_sent(meeting, recipient)

  defp mark_confirmed(_meeting, _recipient, _failure), do: :ok

  defp content(meeting, nil), do: AppointmentBuilder.for_reapproval(meeting)

  defp content(meeting, original) do
    AppointmentBuilder.for_reschedule(meeting, %{
      start_time: parse_datetime(original["start_time"]),
      end_time: parse_datetime(original["end_time"]),
      attendee_video_url: original["attendee_video_url"]
    })
  end

  # A move the host made, in their own calendar
  # (`Tymeslot.Bookings.FollowCalendar.execute/4`) or in Tymeslot
  # (`Tymeslot.Bookings.Reschedule.execute/4`): the organiser's copy says so
  # rather than naming the attendee.
  defp moved_by_host(%{"moved_by" => "host"}), do: %{moved_by: :host}
  defp moved_by_host(%{"acted_by" => "host"}), do: %{acted_by: :host}
  defp moved_by_host(_attendee), do: %{}

  defp parse_datetime(iso) when is_binary(iso) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(iso)
    datetime
  end
end
