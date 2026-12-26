defmodule Tymeslot.Meetings.ProviderRelease do
  @moduledoc """
  Takes a meeting that has ended (cancelled, declined, expired) off the
  organiser's calendar and video provider.

  Both are deletion jobs, queued in the transaction that ends the meeting, so
  that a meeting is never left ended with its event or its room still
  standing. `{:error, reason}` is the caller's cue to roll back.
  """

  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Workers.VideoSyncWorker

  @doc "Queues the deletion of the meeting's calendar event and of its video room."
  @spec release_event_and_room(Meeting.t()) :: :ok | {:error, term()}
  def release_event_and_room(%Meeting{} = meeting) do
    with :ok <- Meetings.cancel_calendar_event(meeting), do: release_room(meeting)
  end

  @doc """
  Queues the deletion of the meeting's video room alone, for a meeting whose
  calendar event is already gone.

  Whether an integration can still reach the room is decided inside the job:
  a severed `video_integration_id` does not mean the room stopped existing.
  """
  @spec release_room(Meeting.t()) :: :ok | {:error, term()}
  def release_room(%Meeting{video_room_id: nil}), do: :ok
  def release_room(%Meeting{organizer_user_id: nil}), do: :ok

  def release_room(%Meeting{} = meeting) do
    with {:ok, _scheduled} <- VideoSyncWorker.enqueue(meeting.id, "delete"), do: :ok
  end
end
