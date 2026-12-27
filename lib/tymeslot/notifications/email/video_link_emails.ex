defmodule Tymeslot.Notifications.Email.VideoLinkEmails do
  @moduledoc """
  Sends the join link to the people of a meeting that was announced before
  its video room existed, or whose room was deleted at its provider and made
  again, each with their own link and an updated calendar entry: the booker,
  or every live participant of a group meeting, and their guests. The host is
  not written to; their calendar and dashboard show it.

  `Tymeslot.Meetings.VideoRoomAttachment` schedules the job as it attaches
  the room, and only for a meeting whose announcement went out without a
  link, or with one that no longer works (`"replaces_earlier"`).

  Not everyone on such a meeting is owed the email:

    * somebody whose own confirmation is still to be sent finds the link in
      it, since emails are composed as they are sent;
    * a group seat booked with a series was told its links come with the
      reminders, as were its guests, and is written to only when a link it may
      have had since stops working;
    * a guest who declined is not coming.

  An email about the meeting that was already being sent when the room came is
  the exception to the first of these: it was composed without the link, and
  whom it reached is known only once it ends. So the job waits for it.

  Each send is claimed on the job (`DeliveryClaims`), so a retry writes only
  to whoever was missed.

  Also here is the one email about links that goes to the host: that of the
  rooms which could not be found (`handle_video_room_out_of_reach/1`).
  """

  require Logger

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Clock
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Jobs
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Meetings.UnreachedRoomQueries
  alias Tymeslot.Meetings.VideoRoomReplacement
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.Email.MeetingEmails
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Notifications.Relevance
  alias Tymeslot.Workers.SnoozePolicy

  @behaviour Handler

  @not_confirmed "Meeting not confirmed"
  @slot_void "Meeting time no longer holds"
  @meeting_over "Meeting already over"
  @room_gone "Meeting no longer has a video room"
  @room_settled "No video room needs a look any more"
  @host_gone "Host not found"

  # An email job takes seconds. One still marked as running long after has
  # died with its node, and is not waited for.
  @wait_seconds 10
  @longest_wait_seconds 10 * 60
  @max_waits div(@longest_wait_seconds, @wait_seconds)

  @impl Handler
  def expected_discard?(reason),
    do:
      reason in [@not_confirmed, @slot_void, @meeting_over, @room_gone, @room_settled, @host_gone]

  @doc """
  Sends the link, unless the meeting has been called off, is over, or has
  left its video room since the room was attached. A meeting under way still
  gets it: that is when a guest without a link needs it most.
  """
  @spec handle_video_link_emails(%{String.t() => term()}, Oban.Job.t() | nil) ::
          :ok | {:error, term()} | {:discard, String.t()} | {:snooze, pos_integer()}
  def handle_video_link_emails(%{"meeting_id" => meeting_id} = args, job) do
    if announcement_in_flight?(meeting_id, job),
      do: wait_for_announcement(job),
      else: send_links(meeting_id, job && job.id, args["replaces_earlier"] == true)
  end

  @doc """
  Asks the host to look at the video meetings of `provider` that were not
  found, in one email. A booking that is over or called off by now, or whose
  room was found or let go of since, is left out, and with none left there is
  no email.
  """
  @spec handle_video_room_out_of_reach(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_video_room_out_of_reach(%{"user_id" => user_id, "provider" => provider}) do
    marked = UnreachedRoomQueries.list(user_id, provider)

    with {:ok, meetings} <- still_standing(marked),
         {:ok, user} <- host(user_id),
         :ok <- ask_host(user, provider, meetings) do
      UnreachedRoomQueries.clear(marked)
    end
  end

  defp still_standing(marked) do
    case Enum.filter(marked, &VideoRoomReplacement.standing?/1) do
      [] -> {:discard, @room_settled}
      meetings -> {:ok, meetings}
    end
  end

  defp host(user_id) do
    case UserQueries.get_user(user_id) do
      {:ok, user} -> {:ok, user}
      {:error, :not_found} -> {:discard, @host_gone}
    end
  end

  defp ask_host(user, provider, meetings) do
    case Config.email_service_module().send_video_room_out_of_reach(user, provider, meetings) do
      {:ok, _sent} -> :ok
      {:error, reason} -> DeliveryOutcome.from_error(reason, "Failed to send notification")
    end
  end

  # The job is inserted as the room is attached, so an email job that began
  # before then may have read the meeting without it.
  defp announcement_in_flight?(meeting_id, %Oban.Job{inserted_at: %DateTime{} = attached} = job) do
    DateTime.diff(Clock.utc_now(), attached) < @longest_wait_seconds and
      Jobs.earlier_job_executing?(job.worker, %{"meeting_id" => meeting_id}, %{
        job
        | attempted_at: attached
      })
  end

  defp announcement_in_flight?(_meeting_id, _job), do: false

  # Counted apart from the waits for an email provider that is down, whose
  # patience it would otherwise use up. A wait that could not be recorded is
  # still a wait: `@longest_wait_seconds` bounds it, and sending now would miss
  # whoever the announcement is about to reach.
  defp wait_for_announcement(job) do
    case SnoozePolicy.wait_in_line(job,
           max_snoozes: @max_waits + 1,
           base_seconds: @wait_seconds
         ) do
      {:snooze, _seconds} = snooze -> snooze
      :exhausted -> {:snooze, @wait_seconds}
    end
  end

  defp send_links(meeting_id, job_id, replaces?) do
    MeetingEmails.with_meeting(meeting_id, "video link emails", fn meeting ->
      case overtaken(meeting) do
        nil ->
          metadata = [meeting_id: meeting_id]
          attendees = attendee_results(meeting, job_id, replaces?)
          guests = guest_results(meeting, job_id, replaces?)

          DeliveryOutcome.combine("video link", metadata, [
            DeliveryOutcome.from_results("video link", metadata, attendees),
            DeliveryOutcome.from_guest_results("guest video link", metadata, guests)
          ])

        reason ->
          Logger.info("Skipping video link emails overtaken by a later change",
            meeting_id: meeting_id,
            reason: reason
          )

          {:discard, reason}
      end
    end)
  end

  defp overtaken(meeting) do
    cond do
      not MeetingState.confirmed?(meeting) -> @not_confirmed
      MeetingState.slot_void?(meeting) -> @slot_void
      not Relevance.relevant?(Relevance.meeting_end(meeting)) -> @meeting_over
      is_nil(meeting.meeting_url) -> @room_gone
      true -> nil
    end
  end

  defp attendee_results(meeting, job_id, replaces?) do
    for recipient <- recipients(meeting, replaces?) do
      DeliveryClaims.once(job_id, "video_link:#{recipient_key(recipient)}", fn ->
        Config.email_service_module().send_video_link_to_attendee(
          recipient.email,
          meeting
          |> AppointmentBuilder.from_meeting(recipient, nil)
          |> Map.put(:replaces_video_link, replaces?)
        )
      end)
    end
  end

  defp guest_results(meeting, job_id, replaces?) do
    meeting.id
    |> GuestQueries.list_live_for_meeting()
    |> Enum.filter(&guest_owed_link?(&1, meeting, replaces?))
    |> GuestNotifications.with_inviter_details(meeting, AppointmentBuilder.from_meeting(meeting))
    |> Enum.map(fn {guest, details} ->
      DeliveryClaims.once(job_id, "video_link:guest:#{guest.id}", fn ->
        Config.email_service_module().send_guest_video_link(
          guest.email,
          details
          |> GuestNotifications.guest_details(guest)
          |> Map.put(:replaces_video_link, replaces?)
        )
      end)
    end)
  end

  defp recipients(meeting, replaces?) do
    cond do
      MeetingSchema.group?(meeting) ->
        meeting.id
        |> ParticipantQueries.list_live_for_meeting()
        |> Enum.filter(&seat_owed_link?(&1, &1.confirmation_sent_at, replaces?))
        |> Enum.map(&Recipient.from_participant/1)

      meeting.attendee_email_sent or confirmed_with_series?(meeting) ->
        Meetings.recipients(meeting)

      true ->
        []
    end
  end

  defp seat_owed_link?(%{series_id: nil}, confirmed_at, _replaces?),
    do: not is_nil(confirmed_at)

  defp seat_owed_link?(_booked_with_series, _confirmed_at, replaces?), do: replaces?

  defp guest_owed_link?(%{status: :declined}, _meeting, _replaces?), do: false

  defp guest_owed_link?(%{participant: %ParticipantSchema{} = seat} = guest, _meeting, replaces?),
    do: seat_owed_link?(seat, guest.confirmation_sent_at, replaces?)

  defp guest_owed_link?(guest, meeting, _replaces?),
    do: not is_nil(guest.confirmation_sent_at) or confirmed_with_series?(meeting)

  # A session of a series is confirmed by the series' own email, which stamps
  # nothing on the session. It owes a link only once it has been rescheduled
  # on its own.
  defp confirmed_with_series?(meeting), do: not is_nil(meeting.series_id)

  defp recipient_key(%Recipient{kind: :participant, participant_id: id}), do: "participant:#{id}"
  defp recipient_key(%Recipient{}), do: "attendee"
end
