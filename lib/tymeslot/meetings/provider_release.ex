defmodule Tymeslot.Meetings.ProviderRelease do
  @moduledoc """
  Takes a meeting that has ended (cancelled, declined, expired) off the
  organiser's calendar and video provider, once the write that ended it has
  committed.

  Both are deletion jobs, and each is best-effort: one that cannot be queued
  is logged or reported, and whatever the caller still owes (the refund, the
  emails) goes ahead. A room left behind by a cancelled meeting is picked up
  by `Tymeslot.Workers.OrphanedVideoRoomScanWorker`.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.CommittedStep
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Workers.VideoSyncWorker

  @doc "Queues the deletion of the meeting's calendar event and of its video room."
  @spec release_event_and_room(Meeting.t()) :: :ok
  def release_event_and_room(%Meeting{} = meeting) do
    CommittedStep.run(meeting, "cancel calendar event", fn ->
      Meetings.cancel_calendar_event(meeting)
    end)

    release_room(meeting)
  end

  @doc """
  Queues the deletion of the meeting's video room alone, for a meeting whose
  calendar event is already gone.

  Whether an integration can still reach the room is decided inside the job:
  a severed `video_integration_id` does not mean the room stopped existing.
  """
  @spec release_room(Meeting.t()) :: :ok
  def release_room(%Meeting{video_room_id: nil}), do: :ok
  def release_room(%Meeting{organizer_user_id: nil}), do: :ok

  def release_room(%Meeting{} = meeting) do
    CommittedStep.run(meeting, "release video room", fn ->
      with {:error, reason} <- VideoSyncWorker.enqueue(meeting.id, "delete") do
        Logger.warning("Failed to enqueue deletion of an ended meeting's video room",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )
      end
    end)

    :ok
  end
end
