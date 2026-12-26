defmodule Tymeslot.Bookings.MoveEffects do
  @moduledoc """
  What a booking owes when its time changes, queued in the transaction that
  writes the time, so that the change commits with all of it or not at all.

  Shared by a reschedule in Tymeslot (`Tymeslot.Bookings.Reschedule`) and a
  move followed from the host's calendar (`Tymeslot.Bookings.FollowCalendar`).
  An end changed there moves the video room alone
  (`Tymeslot.Meetings.ExternalCalendarChanges.apply_end_change/2`).
  An `{:error, reason}` from either function is the caller's cue to roll back.
  """

  alias Tymeslot.Bookings.RescheduleLocation
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Workers.VideoSyncWorker

  @doc """
  Queues the update that moves the provider's side of the meeting's video
  room (Zoom, say) to its new time.

  A job of its own, so a transient refusal by the provider is retried instead
  of leaving the room permanently out of step; a provider without a
  server-side meeting object resolves to `:ok` inside it. The booking's own
  join URLs either stay valid across the move or are rebuilt by whoever writes
  the time. Whether an integration can still reach the room is decided inside
  the job by `IntegrationResolver`, so a meeting whose integration was
  disconnected is still synced rather than left advertising the old time. A
  Teams meeting attached to the booking's own Outlook event moves with the
  event.
  """
  @spec sync_provider_room(MeetingSchema.t()) :: :ok | {:error, term()}
  def sync_provider_room(%MeetingSchema{video_room_id: nil}), do: :ok
  def sync_provider_room(%MeetingSchema{organizer_user_id: nil}), do: :ok

  def sync_provider_room(%MeetingSchema{} = meeting) do
    with {:ok, _status} <- VideoSyncWorker.enqueue(meeting.id, "update"), do: :ok
  end

  @doc """
  Announces that `original` moved to where `updated` now stands.

  A booking not announced yet has its announcement taken over
  (`Events.take_over_announcement/2`): the notice of the move stands in for
  its confirmation. A room still to be created owns the notice and sends it
  once its join link exists (`RescheduleLocation.create_room/3`).

  `opts` are `Events.meeting_rescheduled/3`'s `:moved_by` and `:acted_by`.
  """
  @spec announce(MeetingSchema.t(), MeetingSchema.t(), keyword()) :: :ok | {:error, term()}
  def announce(%MeetingSchema{} = updated, %MeetingSchema{} = original, opts) do
    with :ok <- Events.take_over_announcement(updated, original.start_time),
         {:ok, :not_scheduled} <- RescheduleLocation.create_room(updated, original, opts),
         {:ok, _announced} <- Events.meeting_rescheduled(updated, original, opts) do
      :ok
    else
      {:ok, :scheduled} -> :ok
      {:error, _reason} = error -> error
    end
  end
end
