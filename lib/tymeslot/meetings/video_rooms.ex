defmodule Tymeslot.Meetings.VideoRooms do
  @moduledoc """
  Handles video room integration for meetings.

  This module is responsible for:
  - Adding video rooms to existing meetings
  - Managing video room lifecycle and expiration
  - Coordinating with video providers (MiroTalk, Meet, Teams, etc.)

  Video rooms can be added after a meeting is created, typically by an async worker.
  The room's join URLs are built by `Tymeslot.Meetings.VideoRoomJoinUrls`.

  ## Transaction boundaries

  The external HTTP call to the video provider is made **outside** any database
  transaction. Only the final "attach the generated room to the meeting" write is
  wrapped in a short transaction that re-locks the meeting row and re-checks the
  idempotency condition, so that a concurrent worker that already attached a room
  is detected and the second caller receives `{:ok, meeting}` without a duplicate
  provider call affecting the database. This prevents a slow video provider from
  holding a database connection for the duration of the remote request. That
  write lives in `Tymeslot.Meetings.VideoRoomAttachment`.
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.MeetingProvisioning
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.EventDetails
  alias Tymeslot.Integrations.Video.MeetingContext

  alias Tymeslot.Meetings.{
    MeetingQueries,
    MeetingSchema,
    MeetingState,
    VideoRoomAttachment,
    VideoRoomIntegration,
    VideoRoomJoinUrls
  }

  # Why a room could not be attached that the organiser fixes in their
  # integration settings, logged as expected rather than as a fault.
  @owner_fixable_video_refusals [:video_integration_needs_reauth, :video_integration_inactive]

  # Get Video module dynamically to avoid compile-time warnings with mocks
  @spec video_module() :: module()
  defp video_module do
    AppEnv.get_env(:tymeslot, :video_module, Video)
  end

  @doc """
  Adds a secure video room to an existing meeting.

  This function:
  1. Retrieves the meeting (no transaction) and checks idempotency
  2. Verifies the organizer has video integration enabled (no transaction)
  3. Creates a video room via the configured provider (no transaction — external HTTP)
  4. Generates secure join URLs for organizer and participant (no transaction)
  5. Inside a short transaction: re-locks the meeting, re-checks idempotency,
     and persists the video room attributes
  6. Schedules a calendar event update

  ## Parameters
    - meeting_id: The ID of the meeting to add a video room to

  ## Returns
    - {:ok, meeting} on success with video room attached
    - {:ok, meeting} if the meeting already has a room attached (idempotent)
    - {:error, :meeting_not_found} if meeting doesn't exist
    - {:error, :meeting_released} if the meeting was cancelled or expired,
      before the provider was asked for a room or while it was making one,
      which is then released
    - {:error, :organizer_not_found} if organizer lookup fails
    - {:error, :video_disabled} if video provider is set to "none"
    - {:error, :video_integration_missing} if no video integration configured
    - {:error, :calendar_event_pending} if the room belongs on the booking's
      calendar event (a Teams meeting, or a Google Meet conference) and that
      event, or its Meet conference, is not written yet or cannot be read
      yet, or the event was replaced while the meeting was being attached to it
    - {:error, :video_integration_inactive} if integration is disabled
    - {:error, :video_integration_needs_reauth} if its owner has been asked
      to reconnect the integration, so no call is made
    - {:error, :unknown_provider} if provider is unsupported
    - {:error, :incomplete_video_room} if the provider returned a room carrying
      neither a room id nor a meeting URL
    - {:error, :join_url_unavailable} if the provider could not mint a join URL
      and the room carries no usable URL to fall back on
    - {:error, :database_update_failed} if the final write fails
    - {:error, reason} on other failures

  ## Examples

      iex> add_video_room_to_meeting("meeting-123")
      {:ok, %Meeting{video_room_id: "room-abc", ...}}

      iex> add_video_room_to_meeting("invalid-id")
      {:error, :meeting_not_found}
  """
  @spec add_video_room_to_meeting(String.t()) :: {:ok, MeetingSchema.t()} | {:error, term()}
  def add_video_room_to_meeting(meeting_id) do
    Logger.info("Request to add video room to meeting", meeting_id: meeting_id)

    meeting_id
    |> attach_video_room()
    |> log_attach_outcome(meeting_id)
  end

  defp attach_video_room(meeting_id) do
    with {:ok, meeting} <- fetch_meeting(meeting_id),
         :ok <- still_standing(meeting),
         :not_attached <- attached_status(meeting),
         {:ok, user_id} <- VideoRoomIntegration.organizer_user_id(meeting),
         {:ok, :proceed} <- should_create_video_room(meeting, user_id),
         {:ok, meeting_context} <- create_provider_meeting_room(meeting, user_id),
         {:ok, video_room_attrs} <- build_attrs_or_release(meeting, meeting_context) do
      VideoRoomAttachment.persist(meeting, video_room_attrs)
    else
      {:already_attached, meeting} -> {:ok, meeting}
      {:error, _reason} = error -> error
    end
  end

  defp log_attach_outcome({:ok, _meeting} = ok, meeting_id) do
    Logger.info("Successfully added video room", meeting_id: meeting_id)
    ok
  end

  defp log_attach_outcome({:error, :meeting_not_found} = error, meeting_id) do
    Logger.warning("Attempted to add video room to non-existent meeting", meeting_id: meeting_id)
    error
  end

  # A video integration switched off or waiting to be reconnected is the
  # owner's to fix, and the meeting goes ahead without a room: expected, not a
  # fault.
  defp log_attach_outcome({:error, reason} = error, meeting_id)
       when reason in @owner_fixable_video_refusals do
    Logger.info("Video room not added: the video integration is unavailable",
      meeting_id: meeting_id,
      reason: reason
    )

    error
  end

  # A room waiting for the booking's own calendar event
  # (`:calendar_event_pending`) is the expected first outcome, already logged
  # here as a wait; `Tymeslot.Workers.VideoRoomWorker` logs any other failure
  # once, with what it does about it.
  defp log_attach_outcome({:error, _reason} = error, _meeting_id), do: error

  defp fetch_meeting(meeting_id) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} -> {:ok, meeting}
      {:error, :not_found} -> {:error, :meeting_not_found}
    end
  end

  defp still_standing(%MeetingSchema{status: status}),
    do: if(MeetingState.released_status?(status), do: {:error, :meeting_released}, else: :ok)

  defp attached_status(%MeetingSchema{video_room_id: nil}), do: :not_attached
  defp attached_status(%MeetingSchema{} = meeting), do: {:already_attached, meeting}

  defp should_create_video_room(meeting, user_id) do
    case VideoRoomIntegration.provider_type(meeting, user_id, refuse_needs_reauth: true) do
      {:ok, :none} ->
        Logger.info("Video provider is 'none', skipping video room creation",
          meeting_id: meeting.id
        )

        {:error, :video_disabled}

      {:ok, _provider_type} ->
        {:ok, :proceed}

      error ->
        error
    end
  end

  @spec create_provider_meeting_room(MeetingSchema.t(), integer() | nil) ::
          {:ok, MeetingContext.t()} | {:error, term()}
  defp create_provider_meeting_room(meeting, user_id) do
    case room_placement(meeting) do
      {:ok, placement_opts} ->
        Logger.info("Requesting video room from provider", meeting_id: meeting.id)

        meeting
        |> request_provider_room(user_id, placement_opts)
        |> own_event_if_shared_calendar_refused(meeting, user_id)

      {:calendar_meet, event_id, meet_url} ->
        calendar_meet_context(meeting, user_id, event_id, meet_url)

      {:error, _reason} = error ->
        error
    end
  end

  defp request_provider_room(meeting, user_id, placement_opts) do
    video_module().create_meeting_room(
      user_id,
      [
        integration_id: meeting.video_integration_id,
        meeting_id: meeting.id,
        event_details: EventDetails.from_meeting(meeting),
        creation_key: creation_key(meeting)
      ] ++ placement_opts
    )
  end

  # The same on every retry of one creation, whichever job makes it, and
  # different once the booking let go of a room: a provider that replays the
  # creation would answer with the room deleted since. A reschedule, which can
  # move the booking off its video location and back, advances
  # `ical_sequence`, a seat held again takes a new `calendar_uid`, and a room
  # cleared on its own leaves its `video_room_created_at` behind.
  defp creation_key(meeting) do
    Enum.map_join(
      [
        meeting.id,
        meeting.calendar_uid,
        meeting.ical_sequence,
        meeting.video_room_created_at
      ],
      ":",
      &to_string/1
    )
  end

  # A Teams meeting could not be switched on for the booking's event in a
  # calendar another person shares with the account. The account may still
  # host Teams in its own calendar, so the meeting gets an event of its own
  # there, as for a booking on any other calendar (`:own_event`), rather
  # than the guest being told of the booking with no link at all.
  defp own_event_if_shared_calendar_refused(
         {:error, :teams_not_available_in_shared_calendar},
         meeting,
         user_id
       ) do
    Logger.info(
      "Teams meeting refused on the booking's event in a shared calendar; " <>
        "creating an event of its own",
      meeting_id: meeting.id
    )

    request_provider_room(meeting, user_id, [])
  end

  defp own_event_if_shared_calendar_refused(result, _meeting, _user_id), do: result

  # A room that belongs on the booking's own calendar event waits for that
  # event rather than being made on its own (see
  # `MeetingProvisioning.booking_room_placement/1`). The wait is an ordinary
  # retryable failure, so `Tymeslot.Workers.VideoRoomWorker` retries it and,
  # should the event never arrive, announces the booking without a link.
  defp room_placement(meeting) do
    case MeetingProvisioning.booking_room_placement(meeting) do
      {:calendar_event, attach_opts} ->
        {:ok, attach_opts ++ [adopt_calendar_meeting: true]}

      :awaiting_calendar_event ->
        Logger.info("Video room waits for the booking's calendar event",
          meeting_id: meeting.id
        )

        {:error, :calendar_event_pending}

      :own_event ->
        {:ok, []}

      {:calendar_meet, _event_id, _meet_url} = calendar_meet ->
        calendar_meet
    end
  end

  # The Meet conference Google made on the booking's own event is the
  # booking's room. Like a Teams meeting on that event, it is recorded under
  # the event's id, so it moves and goes with the event, through calendar sync.
  defp calendar_meet_context(meeting, user_id, event_id, meet_url) do
    Logger.info("Using the Meet on the booking's calendar event", meeting_id: meeting.id)

    video_module().existing_room_context(user_id,
      integration_id: meeting.video_integration_id,
      room_id: event_id,
      meeting_url: meet_url,
      meeting_id: meeting.id
    )
  end

  # The provider room exists by the time its attributes are built, and a
  # failure here sends `Tymeslot.Workers.VideoRoomWorker` round again to mint
  # a fresh one. Nothing records the refused room, so
  # `Tymeslot.Workers.OrphanedVideoRoomScanWorker` never sees it: it is
  # released here, on every attempt, or each retry leaves one behind.
  defp build_attrs_or_release(meeting, meeting_context) do
    with {:error, _reason} = error <- build_video_room_attrs(meeting, meeting_context) do
      release_refused_room(meeting, meeting_context)
      error
    end
  end

  # A room placed on the booking's own calendar event (a Teams meeting, or the
  # Meet conference Google made for it) is that event, not a room of its own:
  # deleting it would delete the booking's event, and the retry places the
  # room on the same event again, so nothing leaks.
  defp release_refused_room(%MeetingSchema{provider_event_id: event_id} = meeting, context) do
    case video_module().extract_room_id(context) do
      nil ->
        :ok

      room_id when is_event_room(room_id, event_id) ->
        :ok

      room_id ->
        VideoRoomAttachment.release_unattached_room(meeting, %{
          video_room_id: room_id,
          video_provider: provider_string(context.provider_type)
        })
    end
  end

  @spec build_video_room_attrs(MeetingSchema.t(), MeetingContext.t()) ::
          {:ok, map()} | {:error, :incomplete_video_room | :join_url_unavailable}
  defp build_video_room_attrs(meeting, meeting_context) do
    meeting_url = get_meeting_url_from_context(meeting_context)
    room_id = video_module().extract_room_id(meeting_context)

    case {room_id, meeting_url} do
      {nil, nil} -> reject_incomplete_room(meeting, meeting_context)
      _identified -> complete_video_room_attrs(meeting, meeting_context, room_id, meeting_url)
    end
  end

  # A provider that answers successfully but hands back neither a room id nor a
  # meeting URL has given us nothing to join. Refusing it here keeps the booking
  # free of a room that is flagged as enabled but cannot be entered.
  defp reject_incomplete_room(meeting, meeting_context) do
    Logger.error("Video provider returned a room with no identifier or URL",
      meeting_id: meeting.id,
      provider_type: Map.get(meeting_context, :provider_type)
    )

    {:error, :incomplete_video_room}
  end

  @spec complete_video_room_attrs(MeetingSchema.t(), map(), String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, :join_url_unavailable}
  defp complete_video_room_attrs(meeting, meeting_context, room_id, meeting_url) do
    with {:ok, join_url_attrs} <- VideoRoomJoinUrls.join_url_attrs(meeting, meeting_context) do
      # `uid` is deliberately absent. It is the booking's public identifier,
      # already embedded in the cancel and reschedule links the attendee was
      # sent, so no room may take it over, whatever the provider calls its room.
      {:ok,
       Map.merge(join_url_attrs, %{
         meeting_url: meeting_url,
         video_room_id: room_id,
         video_room_ical_uid: Map.get(meeting_context.room_data, :ical_uid),
         video_provider: provider_string(meeting_context.provider_type),
         video_room_enabled: true,
         video_room_created_at: DateTime.utc_now(),
         video_room_not_found_at: nil
       })}
    end
  end

  # The provider is stored as its string form so a meeting still knows where its
  # room lives after `video_integration_id` is nulled by the integration's
  # `nilify_all` foreign key. Without it a disconnected integration leaves the
  # room unreachable and it lingers on the organiser's provider account.
  defp provider_string(nil), do: nil

  defp provider_string(provider_type) when is_atom(provider_type),
    do: Atom.to_string(provider_type)

  # No catch-all clause: `RoomData` enforces both keys, so `MeetingContext.t()`
  # is covered exhaustively here and Dialyzer rejects an unreachable fallback.
  defp get_meeting_url_from_context(%{room_data: %{meeting_url: meeting_url, room_id: room_id}}) do
    meeting_url || room_id
  end
end
