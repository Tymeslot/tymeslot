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
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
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
  def release(%{id: meeting_id, video_room_id: room_id, provider_event_id: event_id})
      when is_binary(meeting_id) and is_event_room(room_id, event_id) do
    case CalendarEventScheduler.schedule_calendar_replacement(meeting_id, event_id) do
      {:ok, _job} -> {:ok, :calendar_event}
      {:error, reason} -> {:error, reason}
    end
  end

  def release(meeting), do: VideoSyncWorker.enqueue_release(meeting)
end
