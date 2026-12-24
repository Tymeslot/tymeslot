defmodule Tymeslot.Meetings.MovedCalendarEvent do
  @moduledoc """
  Keeps a booking on its calendar event when the host has moved that event to
  another calendar and the calendar no longer knows it by the id the booking
  has (`Tymeslot.Integrations.Calendar.MovedEvent`).

  Asked by `Tymeslot.Meetings.CalendarEventSync` before it writes an event
  anew: a second one would leave the first at the old time, and where the
  event is the booking's video room, a link that still works would be replaced
  and everybody sent another.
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

    * `{:ok, meeting}`: it is there, and the meeting returned names it;
    * `:gone`: it was deleted, by the host or by Tymeslot itself, whose own
      deletion needs no search;
    * `:left`: nothing can tell, so the booking keeps what it has and its host
      is asked to look;
    * `{:error, reason}`: the search failed, or the booking changed meanwhile,
      so it is to be tried again.
  """
  @spec follow(MeetingSchema.t()) :: {:ok, MeetingSchema.t()} | :gone | :left | {:error, term()}
  def follow(%MeetingSchema{} = meeting) do
    if CalendarEventMapping.deleted?(meeting), do: :gone, else: look_for(meeting)
  end

  defp look_for(meeting) do
    case MovedEvent.locate(meeting) do
      {:moved, event_id, calendar_id} -> record(meeting, event_id, calendar_id)
      :in_place -> {:ok, meeting}
      :unknown -> with :ok <- ask_host(meeting), do: :left
      answer -> answer
    end
  end

  # The booking may have been given another event since it was read, and is
  # then left on that one.
  defp record(meeting, event_id, calendar_id) do
    :ok = ExternalCalendar.record_moved_event(meeting, event_id, calendar_id)

    case MeetingQueries.get_meeting(meeting.id) do
      {:ok, %{provider_event_id: ^event_id} = followed} ->
        Logger.info("A booking's calendar event was moved to another calendar, following it",
          meeting_id: meeting.id
        )

        {:ok, followed}

      {:ok, _changed} ->
        {:error, :meeting_changed}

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
