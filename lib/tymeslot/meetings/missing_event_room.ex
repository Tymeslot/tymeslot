defmodule Tymeslot.Meetings.MissingEventRoom do
  @moduledoc """
  What becomes of a booking's video room when the calendar event that was the
  room (`Tymeslot.Integrations.Video.EventRoom`) has been deleted, and
  `Tymeslot.Meetings.CalendarEventSync` writes the booking's event anew.

  The Teams meeting or Meet conference went with the event. So the new event
  is written without the old link, and the booking lets go of the room in the
  write that records the new event: with either alone, the booking would point
  at a room that is gone, or at none with nothing to make another. The room it
  is then given is put on the new event, as for any booking whose calendar
  carries its room, and its link sent to whoever holds the old one
  (`Tymeslot.Meetings.VideoRoomReplacement`).

  A booking whose room is anything else keeps it.
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.CalendarEventBuilder
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.MeetingLocation
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.VideoRoomReplacement
  alias Tymeslot.Repo

  @doc """
  The content of the event replacing the missing one: `event_data`, unless
  that carries the link of the room that went with it.
  """
  @spec event_data(MeetingSchema.t(), map()) :: map()
  def event_data(
        %MeetingSchema{video_room_id: room_id, provider_event_id: event_id} = meeting,
        _with_dead_link
      )
      when is_event_room(room_id, event_id) do
    meeting
    |> struct!(MeetingLocation.without_room(meeting))
    |> CalendarEventBuilder.build_event_data(Meetings.people_for_calendar(meeting))
  end

  def event_data(%MeetingSchema{}, event_data), do: event_data

  @doc """
  Records `created` as the booking's event, and has a room that was the
  missing event replaced. On an error `created` has been deleted again, so
  that a retry starts over, and the booking is as it was.
  """
  @spec record(MeetingSchema.t(), CreatedEvent.t()) :: :ok | {:error, term()}
  def record(
        %MeetingSchema{video_room_id: room_id, provider_event_id: event_id} = meeting,
        created
      )
      when is_event_room(room_id, event_id) do
    recorded =
      Repo.transaction(fn ->
        with {:ok, locked} <- lock_unchanged(meeting),
             {:ok, without_room} <- VideoRoomReplacement.let_go(locked),
             :ok <- CalendarEventMapping.persist(without_room, created, %{}) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case recorded do
      {:ok, :ok} ->
        :ok

      {:error, reason} ->
        CalendarEventMapping.compensate_orphan(meeting, created)
        {:error, reason}
    end
  end

  def record(%MeetingSchema{} = meeting, created),
    do: CalendarEventMapping.persist_or_compensate(meeting, created)

  # The booking may have moved to another location, whose job replaces the
  # event, while the new event was written.
  defp lock_unchanged(%{id: id, video_room_id: room_id, provider_event_id: event_id}) do
    case MeetingQueries.get_meeting_for_update(id) do
      {:ok, %{video_room_id: ^room_id, provider_event_id: ^event_id} = locked} -> {:ok, locked}
      {:ok, _changed} -> {:error, :meeting_changed}
      {:error, :not_found} -> {:error, :not_found}
    end
  end
end
