defmodule Tymeslot.Meetings.VideoRoomRelease do
  @moduledoc """
  Lets go of a provider video room a meeting is about to stop holding: after
  a location change, for a seat held again, for a room made but never
  attached, and when the room's integration is disconnected.

  A room that is the booking's own calendar event (a Teams meeting on the
  same Microsoft account, or a Meet conference Google made for a Google event
  of the same Google account) is not the provider's to delete: deleting it
  would delete the booking's event, which calendar sync still owns. Taking
  the join link off the event is calendar sync's job
  (`Tymeslot.Meetings.CalendarEventReplacement.replace/3`): Graph keeps the
  online meeting on an Outlook event for good once set, so that event is
  replaced with a new one, while a Google event has its conference taken off
  in place. It runs in the calendar queue, one write per meeting at a time,
  so it cannot race the update the same location change enqueued there. The
  video queue does not wait for it, though: a later move back to the same
  provider can attach a room to the event meanwhile. Both sides check the
  meeting again before writing (`CalendarEventReplacement.replace/3`,
  `Tymeslot.Meetings.VideoRoomAttachment.persist/2`), so whichever writes
  first, the other gives way.

  Any other room is deleted at its provider by a `"release"` job
  (`Tymeslot.Workers.VideoSyncWorker.enqueue_release/1`).

  `release/1` is for a caller that has already taken the room off the
  meeting, or never put it on; `detach/1` does both. `clear/1` takes off a room
  that is gone already.
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.VideoSyncWorker

  @doc """
  Releases the room `meeting` holds. Pass the meeting as it was *before* the
  room was detached, since the release needs the room's id, provider and
  integration.

  Returns `{:ok, :calendar_event}` when calendar sync takes the room off the
  booking's event, and the queueing result otherwise. An error is returned,
  never logged here: the disconnect transaction rolls back on it.
  """
  @spec release(map()) ::
          {:ok, :calendar_event | :scheduled | :already_scheduled} | {:error, term()}
  def release(%{id: meeting_id, video_room_id: room_id, provider_event_id: event_id} = meeting)
      when is_binary(meeting_id) and is_event_room(room_id, event_id) do
    ical_uid = Map.get(meeting, :provider_event_ical_uid)

    case CalendarEventScheduler.schedule_calendar_replacement(meeting_id, event_id, ical_uid) do
      {:ok, _job} -> {:ok, :calendar_event}
      {:error, reason} -> {:error, reason}
    end
  end

  def release(meeting), do: VideoSyncWorker.enqueue_release(meeting)

  @doc """
  Clears the room off `meeting` (`clear/1`) and releases it, in one
  transaction: if the release cannot be scheduled the meeting keeps its room, so
  a later pass can try again, and a cleared room is never listed for another. A
  room the meeting let go of since it was read is left alone.
  """
  @spec detach(MeetingSchema.t()) :: :ok | {:error, term()}
  def detach(%MeetingSchema{} = meeting) do
    case Repo.transaction(fn -> clear_and_release(meeting) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp clear_and_release(meeting) do
    with {:ok, %MeetingSchema{}} <- clear(meeting),
         {:ok, _released} <- release(meeting) do
      :ok
    else
      {:ok, :changed} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc """
  Clears the room `meeting` was read with off the meeting as it is now. The row
  is locked and compared, as the booking may have moved to another location or
  been given another room since, whose details the clear would wipe:
  `{:ok, :changed}` then, and for a meeting that is gone.
  """
  @spec clear(MeetingSchema.t()) ::
          {:ok, MeetingSchema.t() | :changed} | {:error, Changeset.t()}
  def clear(%MeetingSchema{video_room_id: room_id} = read) do
    Repo.transaction(fn ->
      with {:ok, %{video_room_id: ^room_id} = meeting} <-
             MeetingQueries.get_meeting_for_update(read.id),
           {:ok, cleared} <- MeetingQueries.clear_video_room(meeting) do
        cleared
      else
        {:error, %Changeset{} = changeset} -> Repo.rollback(changeset)
        _gone_or_changed -> :changed
      end
    end)
  end
end
