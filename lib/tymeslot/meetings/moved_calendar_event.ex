defmodule Tymeslot.Meetings.MovedCalendarEvent do
  @moduledoc """
  Keeps a booking on its calendar event when the host has moved that event to
  another calendar and it is no longer where the booking has it
  (`Tymeslot.Integrations.Calendar.MovedEvent`).

  Asked by `Tymeslot.Meetings.CalendarEventSync` before it writes an event
  anew: a second one would leave the first at the old time, and where the
  event is the booking's video room, a link that still works would be replaced
  and everybody sent another. Asked, too, before an event that is not there
  counts as deleted, or a cancelled booking's would stay in the other calendar.
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  alias Tymeslot.Integrations.Calendar.MovedEvent
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.VideoRoomReplacement

  require Logger

  @doc """
  Looks for the event of `meeting`, reported missing.

    * `{:ok, meeting, address}`: it is there, and the meeting returned names
      it. `address` is for the data of an update, which has to say which
      document of a CalDAV calendar it is;
    * `:gone`: it was deleted, by the host or by Tymeslot itself, whose own
      deletion needs no search;
    * `:left`: nothing can tell, so the booking keeps what it has and its host
      is asked to look;
    * `{:error, reason}`: the search failed, or the booking changed meanwhile,
      so it is to be tried again.
  """
  @spec follow(MeetingSchema.t()) ::
          {:ok, MeetingSchema.t(), map()} | :gone | :left | {:error, term()}
  def follow(%MeetingSchema{} = meeting) do
    if CalendarEventMapping.deleted?(meeting), do: :gone, else: look_for(meeting)
  end

  @doc """
  `meeting` as it would name its event where that is now, with what the deletion
  is to be told besides, for the event of a booking that expects none to be
  deleted there. `:gone` when it was deleted, and `:unproven` when nothing can
  tell whether it was: a calendar refuses for good to be searched, its UID was
  never learnt, or only a guest's copy was found. That does not hold a deletion
  up, since the host mostly deleted the event themselves, and is not to be told
  that it could not be.

  `{:error, reason}` when the search has to be made again.
  """
  @spec to_delete(MeetingSchema.t()) ::
          {:ok, MeetingSchema.t(), keyword()} | :gone | :unproven | {:error, term()}
  def to_delete(%MeetingSchema{} = meeting) do
    if CalendarEventMapping.deleted?(meeting), do: :gone, else: find_to_delete(meeting)
  end

  defp find_to_delete(meeting) do
    case MovedEvent.locate(meeting) do
      {:moved, event_id, calendar_id} ->
        {:ok, %{meeting | provider_event_id: event_id, calendar_path: calendar_id}, []}

      {:document, %{provider_event_id: href}, calendar_id} ->
        {:ok, %{meeting | calendar_path: calendar_id}, [provider_event_id: href]}

      {:error, :event_search_refused} ->
        :unproven

      {:error, _reason} = error ->
        error

      :unknown ->
        :unproven

      :in_place ->
        {:ok, meeting, []}

      :gone ->
        :gone
    end
  end

  defp look_for(meeting) do
    case MovedEvent.locate(meeting) do
      {:moved, event_id, calendar_id} -> record(meeting, event_id, calendar_id)
      {:document, event, calendar_id} -> record_document(meeting, event, calendar_id)
      :in_place -> {:ok, meeting, %{}}
      :unknown -> with :ok <- ask_host(meeting), do: :left
      answer -> answer
    end
  end

  # The booking may have been given another event since it was read, and is
  # then left on that one.
  defp record(meeting, event_id, calendar_id) do
    :ok = ExternalCalendar.record_moved_event(meeting, event_id, calendar_id)
    followed(meeting, &(&1.provider_event_id == event_id), %{})
  end

  # The document's own address is not the booking's to keep
  # (`CalendarEventMapping`), so this write is told it.
  defp record_document(meeting, event, calendar_id) do
    :ok = ExternalCalendar.record_calendar_path(meeting, calendar_id)

    followed(meeting, &(&1.calendar_path == calendar_id), %{
      provider_event_id: event.provider_event_id,
      raw_ical: event.raw_ical,
      etag: event.etag,
      keep_stored_alarms: true
    })
  end

  defp followed(meeting, on_event?, address) do
    case MeetingQueries.get_meeting(meeting.id) do
      {:ok, current} ->
        if on_event?.(current) do
          Logger.info("A booking's calendar event is not where it was written, following it",
            meeting_id: meeting.id
          )

          {:ok, current, address}
        else
          {:error, :meeting_changed}
        end

      {:error, :not_found} ->
        {:error, :meeting_not_found}
    end
  end

  # Where the event is the video room, what the host has to check is its link.
  defp ask_host(%{video_room_id: room_id, provider_event_id: event_id} = meeting)
       when is_event_room(room_id, event_id),
       do: VideoRoomReplacement.ask_host(meeting)

  defp ask_host(meeting) do
    Logger.warning("A booking's calendar event is not where it was, asking the host",
      meeting_id: meeting.id
    )

    ExternalCalendar.notify_event_missing(meeting)
  end
end
