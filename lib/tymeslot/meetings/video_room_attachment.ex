defmodule Tymeslot.Meetings.VideoRoomAttachment do
  @moduledoc """
  Attaches a video room the provider has already created to its meeting, and
  lets go of one the provider no longer has.

  The last step of `Tymeslot.Meetings.VideoRooms.add_video_room_to_meeting/1`,
  and the only one inside a database transaction: the provider call happens
  before it, so a slow provider never holds a connection. The meeting row is
  re-locked and re-checked here, so a concurrent worker that attached a room
  first wins and this one's room is released, and a room created for a
  location the meeting has since left, or for a meeting cancelled or expired
  meanwhile, is released instead of attached.

  Every way a room reaches a booking passes through here: the booking's own
  job, its recovery, the daily scan and a reconnected integration. So this is
  also where the link is sent to the people of a meeting already announced
  without one, or with one that no longer works (`announced_without_link_at`).
  The mark is cleared and the email job queued in the attaching transaction, so
  each such announcement is followed by the link once.

  A meeting that moved while its room was being created is attached the room
  too, which the provider still holds at the old time. Whatever moved it had no
  room to move along, so the attaching transaction queues that update itself.
  """

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Meetings.{MeetingLocation, MeetingQueries, MeetingSchema, MeetingState}
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.VideoRoomJoinUrls
  alias Tymeslot.Meetings.VideoRoomRelease
  alias Tymeslot.Repo
  alias Tymeslot.Workers.VideoSyncWorker

  # How long after the meeting ends its room is still wanted.
  @expires_after_end_seconds 1800

  @doc """
  Writes `video_room_attrs` onto `meeting` under the row lock, then schedules
  the calendar update that carries the join link into the calendar event.

  Returns `{:ok, meeting}` when the room was attached, or when it was not
  because another writer attached one first or the meeting moved to another
  location (its room is then released); `{:error, :calendar_event_pending}`
  when the room was placed on a booking calendar event the meeting has since
  left; `{:error, :meeting_released}` when the meeting was cancelled or
  expired since it was read (the room is then released); `{:error, reason}`
  when the write failed.
  """
  # The room was created for the integration `meeting` named when it was read,
  # before the provider call. A reschedule can move the meeting to another
  # location while that call is in flight, and attaching the room anyway would
  # hand an in-person meeting a join link. So the integration is re-checked
  # under the lock too, and a room created for a location the meeting has left
  # is released rather than attached.
  #
  # A room placed on the booking's own calendar event (a Teams meeting, or the
  # Meet conference Google made for it; see
  # `Tymeslot.Integrations.MeetingProvisioning.booking_room_placement/1`) is
  # that event, so its room id is the event id the meeting was read with. The
  # calendar queue can replace that event meanwhile
  # (`Tymeslot.Meetings.CalendarEventReplacement.replace/3`), and the room would then
  # be recorded on an event that is gone. So the event is re-checked under the
  # lock as well, and a room placed on an event the meeting has left is not
  # attached: the job waits and places it again on the event the meeting now
  # has. The online meeting goes with the event it was put on.
  @spec persist(MeetingSchema.t(), map()) ::
          {:ok, MeetingSchema.t()} | {:error, term()}
  def persist(%MeetingSchema{} = meeting, video_room_attrs) do
    fn ->
      case MeetingQueries.get_meeting_for_update(meeting.id) do
        {:ok, locked_meeting} -> attach_to_locked(locked_meeting, meeting, video_room_attrs)
        {:error, :not_found} -> Repo.rollback(:meeting_not_found)
      end
    end
    |> Repo.transaction()
    |> settle(meeting, video_room_attrs)
  end

  defp settle({:ok, {:attached, updated_meeting}}, _meeting, _attrs) do
    # Schedule the calendar update only once we have definitively attached the
    # video room in this call path.
    unless rides_booking_event?(updated_meeting),
      do: refresh_calendar_event(updated_meeting)

    {:ok, updated_meeting}
  end

  defp settle({:ok, {:location_changed, moved_meeting}}, meeting, video_room_attrs) do
    Logger.info("Meeting changed location while its video room was created; releasing it",
      meeting_id: moved_meeting.id
    )

    release_unattached_room(meeting, video_room_attrs)
    {:ok, moved_meeting}
  end

  defp settle({:ok, {:meeting_released, released_meeting}}, meeting, video_room_attrs) do
    Logger.info("Meeting was released while its video room was created; releasing the room",
      meeting_id: released_meeting.id
    )

    if releasable?(video_room_attrs, released_meeting, meeting),
      do: release_unattached_room(meeting, video_room_attrs)

    {:error, :meeting_released}
  end

  defp settle({:ok, {:calendar_event_replaced, replaced_meeting}}, _meeting, _attrs) do
    Logger.info(
      "Booking's calendar event was replaced while its video room was placed on it; placing it again",
      meeting_id: replaced_meeting.id
    )

    {:error, :calendar_event_pending}
  end

  defp settle({:ok, {:already_attached, existing_meeting}}, meeting, video_room_attrs) do
    release_duplicate(meeting, existing_meeting, video_room_attrs)
    {:ok, existing_meeting}
  end

  defp settle({:error, reason} = error, meeting, video_room_attrs) do
    # The one place a room id is logged in the clear, deliberately. The
    # write that would have recorded it failed, so the room exists on the
    # provider and nothing in the database points at it: without the id and
    # URL here there is no way to find it again and delete it. Everywhere
    # else the row is reachable by `meeting_id` and the logs carry
    # `room_ref` instead.
    Logger.error("Failed to persist video room attachment",
      meeting_id: meeting.id,
      reason: LogFormat.reason(reason),
      orphaned_video_room_id: Map.get(video_room_attrs, :video_room_id),
      orphaned_meeting_url: Map.get(video_room_attrs, :meeting_url)
    )

    error
  end

  # The room a losing concurrent creator made exists on the provider and
  # nothing in the database points at it, so it is released, unless it is the
  # very room that won (a provider that hands back the same room twice) or
  # the booking's own calendar event: a room placed on that event is the
  # event, and releasing it would replace the booking's calendar entry.
  defp release_duplicate(meeting, existing_meeting, video_room_attrs) do
    if releasable?(video_room_attrs, existing_meeting, meeting) do
      Logger.info("Video room already attached by a concurrent writer; releasing this one",
        meeting_id: existing_meeting.id
      )

      release_unattached_room(meeting, video_room_attrs)
    else
      # This room is the attached one, or the booking's own calendar event.
      Logger.info("Video room already attached by a concurrent writer; nothing to release",
        meeting_id: existing_meeting.id
      )
    end
  end

  defp releasable?(%{video_room_id: room_id}, existing_meeting, meeting)
       when is_binary(room_id) do
    room_id != existing_meeting.video_room_id and
      not is_event_room(room_id, existing_meeting.provider_event_id) and
      not is_event_room(room_id, meeting.provider_event_id)
  end

  defp releasable?(_video_room_attrs, _existing_meeting, _meeting), do: false

  # A room placed on the booking's own calendar event is already on that
  # event, which the calendar shows with its join link: a Teams meeting, or
  # the Meet conference Google made for it. Rewriting the event would add
  # nothing, and where its provider lists the guest on it, mail them an update.
  defp rides_booking_event?(%MeetingSchema{video_room_id: room_id, provider_event_id: event_id}),
    do: is_event_room(room_id, event_id)

  @doc """
  Has calendar sync write the booking's event again, after the video room it
  carries the link of changed. Always `:ok`: a failure to enqueue is logged.
  """
  @spec refresh_calendar_event(MeetingSchema.t()) :: :ok
  def refresh_calendar_event(meeting) do
    case CalendarEventScheduler.schedule_calendar_update(meeting.id) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to schedule calendar update after video room change",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )
    end
  end

  defp attach_to_locked(%MeetingSchema{} = locked_meeting, meeting, video_room_attrs) do
    if MeetingState.released_status?(locked_meeting.status),
      do: {:meeting_released, locked_meeting},
      else: attach_to_standing(locked_meeting, meeting, video_room_attrs)
  end

  defp attach_to_standing(
         %MeetingSchema{video_room_id: nil, video_integration_id: integration_id} = locked_meeting,
         %MeetingSchema{video_integration_id: integration_id} = meeting,
         video_room_attrs
       ) do
    if left_booking_event?(locked_meeting, meeting, video_room_attrs) do
      {:calendar_event_replaced, locked_meeting}
    else
      moved? = moved?(locked_meeting, meeting)

      attrs =
        video_room_attrs
        |> Map.put(:video_room_expires_at, expires_at(locked_meeting))
        |> Map.merge(link_owed_attrs(locked_meeting))
        |> Map.merge(moved_link_attrs(locked_meeting, video_room_attrs, moved?))

      with {:ok, updated_meeting} <- update_meeting_with_video_room(locked_meeting, attrs),
           :ok <- send_owed_link(locked_meeting),
           :ok <- move_room(updated_meeting, moved?) do
        {:attached, updated_meeting}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  defp attach_to_standing(%MeetingSchema{video_room_id: nil} = moved_meeting, _meeting, _attrs),
    do: {:location_changed, moved_meeting}

  # Another worker won the race; keep the existing attachment.
  defp attach_to_standing(%MeetingSchema{} = already_attached, _meeting, _attrs),
    do: {:already_attached, already_attached}

  defp expires_at(%MeetingSchema{end_time: end_time}),
    do: DateTime.add(end_time, @expires_after_end_seconds, :second)

  # Whether the meeting changed its times since the room was asked for.
  defp moved?(locked_meeting, meeting) do
    DateTime.compare(locked_meeting.start_time, meeting.start_time) != :eq or
      DateTime.compare(locked_meeting.end_time, meeting.end_time) != :eq
  end

  # Join links that stop working some time after the start they were built for
  # are built again for the new one; every other link is kept.
  defp moved_link_attrs(_locked_meeting, _video_room_attrs, false), do: %{}

  defp moved_link_attrs(locked_meeting, video_room_attrs, true) do
    locked_meeting
    |> Map.merge(Map.take(video_room_attrs, [:video_room_id, :meeting_url]))
    |> VideoRoomJoinUrls.refreshed_join_url_attrs(locked_meeting.start_time)
  end

  # A room on the booking's own calendar event moves with that event, and one
  # with no id (a static custom link) has no times to move.
  defp move_room(_meeting, false), do: :ok
  defp move_room(%MeetingSchema{video_room_id: nil}, true), do: :ok

  defp move_room(%MeetingSchema{} = meeting, true) do
    if rides_booking_event?(meeting) do
      :ok
    else
      Logger.info("Meeting moved while its video room was created; moving the room",
        meeting_id: meeting.id
      )

      with {:ok, _status} <- VideoSyncWorker.enqueue(meeting.id, "update"), do: :ok
    end
  end

  # The link is a new revision of the calendar entry its email carries, which
  # calendar clients ignore at a sequence they have already seen.
  defp link_owed_attrs(%MeetingSchema{announced_without_link_at: nil}), do: %{}

  defp link_owed_attrs(%MeetingSchema{ical_sequence: sequence}),
    do: %{announced_without_link_at: nil, ical_sequence: sequence + 1}

  defp send_owed_link(%MeetingSchema{announced_without_link_at: nil}), do: :ok

  # A meeting that had a room before, let go of on its own
  # (`Tymeslot.Meetings.VideoRoomReplacement`), still records when that was
  # made, and its people hold a link that no longer works.
  defp send_owed_link(%MeetingSchema{id: meeting_id, video_room_created_at: earlier_room}) do
    # Each seat of a group meeting is a calendar entry of its own.
    _seats = ParticipantQueries.bump_ical_sequence_for_meeting(meeting_id)

    EmailScheduler.schedule_video_link_emails(meeting_id,
      replaces_earlier: not is_nil(earlier_room)
    )
  end

  # Whether the room was placed on the booking's calendar event as `meeting`
  # was read, and the locked meeting is on another event now.
  defp left_booking_event?(
         %MeetingSchema{provider_event_id: event_id},
         %MeetingSchema{provider_event_id: event_id},
         _attrs
       ),
       do: false

  defp left_booking_event?(_locked_meeting, %MeetingSchema{provider_event_id: event_id}, %{
         video_room_id: room_id
       })
       when is_event_room(room_id, event_id),
       do: true

  defp left_booking_event?(_locked_meeting, _meeting, _attrs), do: false

  @doc """
  Enqueues deletion of a provider room created for `meeting` that was never
  attached to it, so nothing in the database points at it. `video_room_attrs`
  carries the room's `:video_room_id` and `:video_provider`.

  Best-effort: a failure to enqueue is logged with the room id in the clear,
  the one way left to find the room again, and never returned.
  """
  @spec release_unattached_room(MeetingSchema.t(), map()) :: :ok
  def release_unattached_room(meeting, %{video_room_id: room_id} = video_room_attrs)
      when is_binary(room_id) do
    room = %{
      meeting
      | video_room_id: room_id,
        video_room_ical_uid: video_room_attrs[:video_room_ical_uid],
        video_provider: video_room_attrs.video_provider
    }

    case VideoRoomRelease.release(room) do
      {:ok, _status} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to enqueue release of an unattached video room",
          meeting_id: meeting.id,
          orphaned_video_room_id: room_id,
          reason: LogFormat.reason(reason)
        )
    end
  end

  # A provider with no room id (a static custom link) has nothing to delete.
  def release_unattached_room(_meeting, _video_room_attrs), do: :ok

  @doc """
  Lets go of a room the provider no longer has: clears it off `meeting`, unless
  the booking has let go of it since (`VideoRoomRelease.clear/1`), so the clean-up scans stop finding it and nothing shows its dead join links,
  then has calendar sync refresh the booking's event, which still carries
  them. Nobody is emailed, and no other room is made: whoever deleted the
  rooms of upcoming bookings, by disconnecting their integration, was told
  that the links their guests hold stop working.

  Only a booking that still expects its calendar event and has not ended by
  `now` is refreshed. A cancelled or declined booking's event is gone, and
  an update would recreate it; a past one is history.

  Always `:ok`: the room is gone either way. A failed write leaves the room
  id in place, so the clean-up scans retry it harmlessly.
  """
  @spec forget(MeetingSchema.t(), DateTime.t()) :: :ok
  def forget(%MeetingSchema{} = meeting, now \\ Clock.utc_now()) do
    case VideoRoomRelease.clear(meeting) do
      {:ok, :changed} ->
        :ok

      {:ok, updated} ->
        if MeetingState.expects_calendar_event?(updated) and
             DateTime.after?(updated.end_time, now),
           do: refresh_calendar_event(updated)

        :ok

      {:error, changeset} ->
        Logger.warning("Failed to clear a video room the provider no longer has",
          meeting_id: meeting.id,
          errors: LogFormat.reason(changeset.errors)
        )

        :ok
    end
  end

  # The room's link becomes the meeting's location, unless it is also held
  # somewhere named: the address is recorded nowhere else. Decided on the
  # locked row, as the location may have changed since the room was asked for.
  @spec update_meeting_with_video_room(MeetingSchema.t(), map()) ::
          {:ok, MeetingSchema.t()} | {:error, :database_update_failed}
  defp update_meeting_with_video_room(meeting, video_room_attrs) do
    location = MeetingLocation.place(meeting) || video_room_attrs.meeting_url

    case MeetingQueries.update_meeting(meeting, Map.put(video_room_attrs, :location, location)) do
      {:ok, updated_meeting} ->
        Logger.info("Video room added successfully",
          meeting_id: meeting.id,
          room_ref: Redactor.fingerprint(video_room_attrs.video_room_id)
        )

        {:ok, updated_meeting}

      {:error, changeset} ->
        Logger.error("Failed to update meeting with video room",
          meeting_id: meeting.id,
          errors: LogFormat.reason(changeset.errors)
        )

        {:error, :database_update_failed}
    end
  end
end
