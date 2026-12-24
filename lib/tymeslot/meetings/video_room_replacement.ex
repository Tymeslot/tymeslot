defmodule Tymeslot.Meetings.VideoRoomReplacement do
  @moduledoc """
  What becomes of a booking whose provider answers that its video room does
  not exist, when `Tymeslot.Workers.VideoSyncWorker` moves it to a new time.
  The host deleted the meeting in Zoom, Teams or Nextcloud Talk, and the
  link its people hold no longer opens anything.

  The booking lets go of the dead link and gets a new room through
  `Tymeslot.Workers.VideoRoomWorker`, retried and recovered as any other.
  `Tymeslot.Meetings.VideoRoomAttachment` then puts the new link in the
  calendar event and emails it once to whoever was told of the meeting. That
  holds for a booking already under way too: its people are looking for the
  room then. One that is over or was called off is left alone.

  Only the integration that made the room can say it is gone. Once that one is
  disconnected the booking names none, and the update goes through whichever
  the host has connected for the same provider
  (`Tymeslot.Integrations.Video.IntegrationResolver`), perhaps on another
  account, which answers "not found" for a room that is still there. The
  room and its link are then kept, and the host is asked to look.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.{MeetingQueries, MeetingSchema, MeetingState}
  alias Tymeslot.Meetings.VideoRoomAttachment
  alias Tymeslot.Repo
  alias Tymeslot.Workers.VideoRoomWorker

  # A provider can take a moment to find a room it has just made. Until the
  # room is this old "not found" is an error to retry, which the sync job's
  # attempts outlast.
  @settled_after_seconds 300

  @doc """
  Acts on the answer "not found" for the room `meeting` was read with, given
  the integration the update went through.

  `{:error, :meeting_not_found}` for a room too new to be judged, and
  `{:error, reason}` when the booking could not be written, leave the
  booking as it was, for the job to try again.
  """
  @spec room_not_found(MeetingSchema.t(), pos_integer()) :: :ok | {:error, term()}
  def room_not_found(%MeetingSchema{video_integration_id: id} = meeting, id), do: replace(meeting)

  def room_not_found(%MeetingSchema{} = meeting, _other_integration_id) do
    if out_of_reach?(meeting) do
      Logger.warning(
        "Booking's video room not found on the account connected now, telling the host",
        meeting_id: meeting.id
      )

      EmailScheduler.schedule_video_room_out_of_reach(meeting.id)
    else
      :ok
    end
  end

  @doc """
  Whether `meeting` still stands and holds a room made on an integration
  that has been disconnected since.
  """
  @spec out_of_reach?(MeetingSchema.t()) :: boolean()
  def out_of_reach?(%MeetingSchema{video_room_id: room_id, video_integration_id: nil} = meeting)
      when is_binary(room_id),
      do: standing?(meeting)

  def out_of_reach?(%MeetingSchema{}), do: false

  # The row is locked and compared, as the booking may have moved to another
  # location, or been given a newer room, since the request that found this
  # one gone was sent.
  defp replace(
         %MeetingSchema{video_room_id: room_id, video_integration_id: integration_id} = read
       ) do
    fn ->
      case MeetingQueries.get_meeting_for_update(read.id) do
        {:ok, %{video_room_id: ^room_id, video_integration_id: ^integration_id} = meeting} ->
          replace_locked(meeting)

        _gone_or_changed ->
          :unchanged
      end
    end
    |> Repo.transaction()
    |> settle(read.id)
  end

  defp replace_locked(meeting) do
    cond do
      not standing?(meeting) -> :unchanged
      just_made?(meeting) -> Repo.rollback(:meeting_not_found)
      true -> replace_room(meeting)
    end
  end

  defp replace_room(meeting) do
    case let_go(meeting) do
      {:ok, cleared} -> {:replaced, cleared}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc """
  Clears a room that is gone off `meeting`, and queues the making of another,
  whose link is then sent to whoever was told of the meeting. A booking that
  is over or was called off, or whose integration was disconnected, gets no
  other room.

  For a caller holding the meeting's row lock, in a transaction it rolls back
  on an error.
  """
  @spec let_go(MeetingSchema.t()) ::
          {:ok, MeetingSchema.t()} | {:error, :replacement_not_queued}
  def let_go(%MeetingSchema{} = meeting) do
    if not is_nil(meeting.video_integration_id) and standing?(meeting),
      do: clear_and_requeue(meeting),
      else: written(MeetingQueries.clear_video_room(meeting))
  end

  # `video_room_created_at` stays, which tells the attachment that the link it
  # sends replaces an earlier one. The mark set here is what makes it send it.
  defp clear_and_requeue(meeting) do
    changes = %{announced_without_link_at: DateTime.truncate(Clock.utc_now(), :second)}

    with {:ok, cleared} <- written(MeetingQueries.clear_video_room(meeting, changes)),
         :ok <- written(VideoRoomWorker.schedule_video_room_creation(meeting.id)),
         do: {:ok, cleared}
  end

  defp written({:error, _not_written}), do: {:error, :replacement_not_queued}
  defp written(written), do: written

  defp settle({:ok, {:replaced, meeting}}, _meeting_id) do
    Logger.warning("Booking's video room was deleted at its provider, making a new one",
      meeting_id: meeting.id
    )

    VideoRoomAttachment.refresh_calendar_event(meeting)
  end

  defp settle({:ok, :unchanged}, meeting_id) do
    Logger.info("Provider video room already gone, and the booking no longer needs it",
      meeting_id: meeting_id
    )
  end

  defp settle({:error, reason} = error, meeting_id) do
    Logger.warning("Could not replace a video room its provider did not find, will retry",
      meeting_id: meeting_id,
      reason: LogFormat.reason(reason)
    )

    error
  end

  defp standing?(meeting) do
    not MeetingState.terminal?(meeting) and not MeetingState.released_status?(meeting.status) and
      DateTime.after?(meeting.end_time, Clock.utc_now())
  end

  defp just_made?(%{video_room_created_at: %DateTime{} = made_at}),
    do: DateTime.diff(Clock.utc_now(), made_at) < @settled_after_seconds

  defp just_made?(_meeting), do: false
end
