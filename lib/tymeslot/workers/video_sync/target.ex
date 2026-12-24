defmodule Tymeslot.Workers.VideoSync.Target do
  @moduledoc """
  What `Tymeslot.Workers.VideoSyncWorker` acts on: a provider room, and
  whichever record holds it.

  The kinds:

    * `:meeting`: a booking's room.
    * `:event_room`: the room of a dashboard calendar event, held by its
      `Tymeslot.CalendarGrid.EventVideoRooms` record.
    * `:released`: a room a booking let go of, held by nothing but the job.
    * `:room`: a room no record ever held, deleted by its provider id.
  """

  alias Tymeslot.CalendarGrid
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Video.EventDetails
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.VideoRoomReplacement

  require Logger

  @type t :: %{
          kind: :meeting | :event_room | :released | :room,
          record: struct() | nil,
          user_id: pos_integer() | nil,
          room_id: String.t() | nil,
          room_ical_uid: String.t() | nil,
          provider: String.t() | nil,
          log: keyword()
        }

  @spec meeting(struct()) :: t()
  def meeting(meeting),
    do: %{
      kind: :meeting,
      record: meeting,
      user_id: meeting.organizer_user_id,
      room_id: meeting.video_room_id,
      room_ical_uid: meeting.video_room_ical_uid,
      provider: meeting.video_provider,
      log: [meeting_id: meeting.id]
    }

  @spec event_room(struct()) :: t()
  def event_room(room),
    do: %{
      kind: :event_room,
      record: room,
      user_id: room.user_id,
      room_id: room.room_id,
      room_ical_uid: nil,
      provider: room.provider,
      log: [calendar_event_video_room_id: room.id]
    }

  @doc "The room of a `\"release\"` job's args."
  @spec released(map()) :: t()
  def released(args),
    do: %{
      kind: :released,
      record: nil,
      user_id: args["organizer_user_id"],
      room_id: args["room_id"],
      room_ical_uid: args["room_ical_uid"],
      provider: args["video_provider"],
      log: [meeting_id: args["meeting_id"]]
    }

  @doc "The room `room_id` of the video integration `integration`."
  @spec room(struct(), String.t()) :: t()
  def room(integration, room_id),
    do: %{
      kind: :room,
      record: nil,
      user_id: integration.user_id,
      room_id: room_id,
      room_ical_uid: nil,
      provider: integration.provider,
      log: [
        video_integration_id: integration.id,
        room_ref: Redactor.fingerprint(room_id)
      ]
    }

  @doc "What an update tells the provider of the room, as `Video.update_meeting_room/2` options."
  @spec changes(t()) :: keyword()
  def changes(%{kind: :meeting, record: meeting}),
    do: [
      # The name the room was created with, so a reschedule renames it to the
      # same value creation would have used.
      topic: EventDetails.from_meeting(meeting).summary,
      start_time: meeting.start_time,
      end_time: meeting.end_time
    ]

  # A grid event's room keeps its name: only its timing follows the event. For
  # Talk that is the lobby; a separate Teams event records the event's own
  # start as its lobby time, so the event itself moves.
  def changes(%{kind: :event_room, record: room}),
    do: [start_time: room.lobby_opens_at, end_time: room.ends_at]

  @doc """
  Acts on the provider's answer that the room an update was for does not
  exist, given the integration the update went through. A booking gets a new
  room (`Tymeslot.Meetings.VideoRoomReplacement`). A grid event's room has
  nothing left to move: its link is in the event's description, which is the
  organiser's to change.
  """
  @spec not_found(t(), pos_integer()) :: :ok | {:error, term()}
  def not_found(%{kind: :meeting, record: meeting}, integration_id),
    do: VideoRoomReplacement.room_not_found(meeting, integration_id)

  def not_found(target, _integration_id) do
    Logger.info("Provider video room already gone, nothing left to update", target.log)
  end

  @doc """
  Acts on the provider's answer that it does not hold the room under its id
  and cannot say whether it was deleted. A booking keeps it, and its host is
  asked to look.
  """
  @spec unaccounted_for(t()) :: :ok | {:error, term()}
  def unaccounted_for(%{kind: :meeting, record: meeting}),
    do: VideoRoomReplacement.ask_host(meeting)

  def unaccounted_for(target) do
    Logger.info("Provider video room not found, nothing left to update", target.log)
  end

  @doc "Records that an update has reached the room."
  @spec reached(t()) :: :ok
  def reached(%{kind: :meeting, record: meeting}), do: VideoRoomReplacement.room_found(meeting)
  def reached(_target), do: :ok

  @doc "Lets go of a room its provider no longer has."
  @spec clear(t()) :: :ok | {:error, term()}
  # The booking's join links are dead and go with the room. Its calendar event
  # is left alone: every booking whose room this job deletes was released or
  # has ended (see `Tymeslot.Meetings.VideoRoomAttachment.forget/2`).
  def clear(%{kind: :meeting, record: meeting}), do: Meetings.forget_video_room(meeting)

  # A grid event's room exists only as this record, so once the room is gone
  # the record goes too, and nothing scans for it again.
  def clear(%{kind: :event_room, record: room}), do: CalendarGrid.forget_event_video_room(room)

  # No record holds these.
  def clear(%{kind: kind}) when kind in [:released, :room], do: :ok
end
