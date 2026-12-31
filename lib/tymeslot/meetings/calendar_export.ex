defmodule Tymeslot.Meetings.CalendarExport do
  @moduledoc """
  The calendar entry a booker adds from the booking page's confirmation step
  or their emails: a solo meeting's, under its uid, or a group-booking seat's
  own, under the seat's management token. A guest adds theirs from their own
  emails, under their RSVP token. Built the way the booking emails build their
  calendar content, so the entry matches what was emailed.

  It comes in two formats:

    * `:ics`, the iCalendar file, for any calendar that imports one;
    * `:google`, the address of Google Calendar's prefilled new-event form
      (`Tymeslot.Meetings.CalendarText.GoogleCalendarLink`). It is refused
      for a request still waiting on the host's approval, which the file
      exports as tentative and the form has no way to mark.
  """

  @type format :: :ics | :google

  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Meetings.BookingTitle
  alias Tymeslot.Meetings.CalendarText.GoogleCalendarLink
  alias Tymeslot.Meetings.CalendarText.IcsGenerator
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingAccess
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Meetings.SeatLookup
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.Notifications.ContentBuilder
  alias Tymeslot.Notifications.GuestNotifications

  @doc """
  Exports a single meeting in `format` (the `.ics` content or the Google
  Calendar address), scoped to its organizer via the same IDOR-safe lookup as
  `Tymeslot.Meetings.get_meeting_by_uid_for_organizer/2`.

  Returns `{:error, :not_found}` for meetings with no live calendar event
  expected right now — cancelled, completed, or under a pending reschedule
  request (`MeetingState.expects_calendar_event?/1`) — so the public download
  URL can't be used to confirm a cancelled booking ever existed, or to
  produce an .ics for a voided time slot.

  A group meeting is refused the same way: its row is the shared slot, and
  each booker's calendar entry is their seat's (`seat/2`).

  Note that nothing writes the `:completed` status: a booking that has
  happened is still `:confirmed`, so a past meeting stays exportable and
  only the other two arms of that predicate are reachable today.

  Runs the meeting through `ContentBuilder.build_appointment_details/1` — the
  same transformation the confirmation/reminder emails use for timezone
  conversion, location, and organizer contact info — carrying over the
  description and custom question answers so the download matches what was
  emailed. The attendee's own video join link is preferred over the generic
  meeting URL, and the title is rendered in the attendee's language, since
  the attendee is exporting their own event.

  A held request (`MeetingState.awaiting_approval?/1`) is exportable — it
  occupies its slot — but must not read as a confirmed meeting to whichever
  calendar it lands on, so it is exported with `STATUS:TENTATIVE`.
  """
  @spec meeting(String.t(), integer(), format()) :: {:ok, String.t()} | {:error, :not_found}
  def meeting(uid, organizer_user_id, format \\ :ics) do
    with {:ok, meeting} <- MeetingAccess.get_meeting_by_uid_for_organizer(uid, organizer_user_id),
         false <- MeetingSchema.group?(meeting),
         true <- exportable?(meeting, format) do
      {:ok, export(meeting, format)}
    else
      _not_found_group_or_inactive -> {:error, :not_found}
    end
  end

  @doc """
  Exports one group-booking seat in `format`, from the seat's management
  token.

  The file is the participant's own calendar entry, the one their emails
  invite them to: the seat's UID (`ParticipantSchema.calendar_uid/1`), their
  name, locale and answers (`Recipient.meeting_as_seen_by/2`). The slot's
  own export (`meeting/3`) refuses a group meeting: the slot is the
  organiser's event, and its file would be a second entry for the booker
  that no later update or cancellation reaches.

  Returns `{:error, :not_found}` for a token naming no live seat, and for a
  seat whose meeting expects no calendar event right now, as
  `meeting/3` does.
  """
  @spec seat(String.t(), format()) :: {:ok, String.t()} | {:error, :not_found}
  def seat(token, format \\ :ics) do
    with {:ok, %{participant: participant, meeting: meeting}} <- SeatLookup.fetch_live_seat(token),
         true <- exportable?(meeting, format) do
      {:ok, meeting |> Recipient.meeting_as_seen_by(participant) |> export(format)}
    else
      _no_live_seat_or_inactive -> {:error, :not_found}
    end
  end

  @doc """
  Exports a guest's calendar entry in `format`, from their RSVP token.

  It is the entry attached to the guest's own emails
  (`GuestNotifications.calendar_details/1`): the guests' join link, and
  nothing private to the booker.

  Returns `{:error, :not_found}` for a token naming no open invitation
  (`Tymeslot.Meetings.Guests.get_open_invitation/1`), and for a guest who has
  declined, until they answer yes or the meeting moves and they are asked
  again.
  """
  @spec guest(String.t(), format()) :: {:ok, String.t()} | {:error, :not_found}
  def guest(token, format \\ :ics) do
    case Guests.get_open_invitation(token) do
      {:ok, %{status: status} = guest} when status != :declined ->
        {:ok, guest |> GuestNotifications.calendar_details() |> render(format)}

      _declined_closed_or_unknown ->
        {:error, :not_found}
    end
  end

  @doc """
  Which calendar entry the booker of `meeting` adds from the booking page's
  confirmation step:

    * `:none` for a booking still unverified
      (`Tymeslot.Meetings.MeetingState.unverified?/1`): the booking page must
      never hold its uid, which opens the public manage pages, before the
      attendee has confirmed their address;
    * `{:seat, token}` for a seat view (`Tymeslot.Meetings.SeatView`): the
      seat's own entry, `seat/2` behind its management token;
    * `:none` for any other group meeting: its uid names the shared slot,
      which is never a booker's to hold, export or manage;
    * `{:meeting, uid}` for a solo booking, exported by `meeting/3`.
  """
  @spec for_booker(map()) :: {:seat, String.t()} | {:meeting, String.t()} | :none
  def for_booker(meeting) do
    if MeetingState.unverified?(meeting), do: :none, else: booker_calendar(meeting)
  end

  defp booker_calendar(meeting) do
    case SeatView.participant_id(meeting) do
      nil -> meeting_calendar(meeting)
      participant_id -> seat_calendar(participant_id)
    end
  end

  defp meeting_calendar(%MeetingSchema{} = meeting) do
    if MeetingSchema.group?(meeting), do: :none, else: {:meeting, meeting.uid}
  end

  defp meeting_calendar(%{uid: uid}) when is_binary(uid), do: {:meeting, uid}
  defp meeting_calendar(_meeting), do: :none

  defp seat_calendar(participant_id) do
    case ParticipantQueries.get(participant_id) do
      {:ok, %ParticipantSchema{management_token: token} = participant} when is_binary(token) ->
        if ParticipantSchema.unverified?(participant),
          do: :none,
          else: {:seat, token}

      _gone ->
        :none
    end
  end

  defp export(meeting, format) do
    meeting
    |> ContentBuilder.build_appointment_details()
    |> Map.merge(%{
      title: BookingTitle.localise(meeting, meeting.attendee_locale),
      description: meeting.description,
      custom_fields_snapshot: meeting.custom_fields_snapshot,
      custom_field_answers: meeting.custom_field_answers,
      meeting_url: meeting.attendee_video_url || meeting.meeting_url,
      status: ics_export_status(meeting)
    })
    |> render(format)
  end

  # In the language of the person adding it and the form of address of the
  # host, as in the emails.
  defp render(%{attendee_locale: locale} = details, format) do
    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(details), fn ->
      case format do
        :ics -> IcsGenerator.generate_ics(details, locale)
        :google -> GoogleCalendarLink.url(details, locale)
      end
    end)
  end

  defp ics_export_status(meeting) do
    if MeetingState.awaiting_approval?(meeting), do: "TENTATIVE", else: "CONFIRMED"
  end

  defp exportable?(meeting, :ics), do: MeetingState.expects_calendar_event?(meeting)

  defp exportable?(meeting, :google),
    do: exportable?(meeting, :ics) and not MeetingState.awaiting_approval?(meeting)
end
