defmodule Tymeslot.Meetings.CalendarEventSync do
  @moduledoc """
  Domain orchestration for synchronising meeting calendar events with the
  configured calendar provider (CalDAV, Google, Outlook).

  This module owns the *what* of calendar synchronisation — the create, update
  and delete flows, including:

  - the create→update fallback when a meeting already carries a provider mapping,
  - the update→create-on-404 recovery, for an event that was deleted and not
    moved (`Tymeslot.Meetings.MovedCalendarEvent`),
  - persistence of the resulting calendar UID / provider event-id mapping back
    onto the meeting, and deletion of an event whose mapping cannot be kept
    (both in `Tymeslot.Meetings.CalendarEventMapping`),
  - leaving an event the host moved while a write waited where it is, or telling
    them that it was not (`Tymeslot.Meetings.CalendarWriteTiming`),
  - replacing a video room that went with a missing event
    (`Tymeslot.Meetings.MissingEventRoom`),
  - sending an error notification to the calendar owner on persistent create
    failures. A change to an existing event that is given up on is reported by
    the worker (`Tymeslot.Meetings.CalendarChangeFailure`).

  Each entry point returns a result that the calling Oban worker
  (`Tymeslot.Workers.CalendarEventWorker`) maps to a retry/error outcome:

    * `:ok`
    * `:skipped`: nothing was written, since the meeting no longer asks for it
    * `{:error, error_type}` — an error category the worker classifies for retry

  The worker owns the *when* (Oban dispatch, timeouts, backoff, retry
  classification); this module owns the *what*. Persistence always flows through
  the relevant query module — no raw `Repo.*` writes live here.
  """

  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.Management, as: CalendarManagement
  alias Tymeslot.Integrations.Calendar.MovedEvent
  alias Tymeslot.Integrations.MeetingProvisioning
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.CalendarEventBuilder
  alias Tymeslot.Meetings.CalendarEventCache
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.CalendarSyncFailure
  alias Tymeslot.Meetings.CalendarWriteTiming
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.MissingEventRoom
  alias Tymeslot.Meetings.MovedCalendarEvent
  require Logger

  @typedoc "`waited?` for a write held up since it was asked for (`update/3`)."
  @type option :: {:waited?, boolean()}

  @doc """
  Tells the owner a create was given up on after waiting out an unreachable or
  rate-limiting calendar, which `create/2` never reports itself. Sends nothing
  for a meeting that is gone, no longer expects an event, or has one already.
  """
  @spec notify_create_abandoned(term(), term()) :: :ok
  def notify_create_abandoned(meeting_id, reason) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        if MeetingState.expects_calendar_event?(meeting) and
             not CalendarEventMapping.recorded?(meeting),
           do: CalendarSyncFailure.notify_owner(meeting, reason)

        :ok

      {:error, :not_found} ->
        :ok
    end
  end

  @doc """
  Creates a calendar event for the given meeting.

  If the meeting already carries a provider event mapping (or an external UID
  from a legacy flow), this switches to an update so all fields stay in sync.
  Does nothing for a meeting that no longer expects an event, and has the event
  deleted again if that happened while it was being created.

  The `attempt` count is used only to decide whether a persistent failure should
  trigger an owner notification. `opts` are those of `update/3`.
  """
  @spec create(term(), pos_integer(), [option()]) :: :ok | :skipped | {:error, term()}
  def create(meeting_id, attempt, opts \\ []) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        ErrorTracking.put_context(user_id: meeting.organizer_user_id)

        # Another worker may already have created the event. OAuth providers
        # persist that mapping in provider_event_id; legacy flows may still
        # carry an external identifier in calendar_uid (copied from uid when
        # the column was added). A group slot held for verification again
        # since this was scheduled expects no event until a seat counts on it,
        # and that seat schedules its own create.
        cond do
          not MeetingState.expects_calendar_event?(meeting) ->
            skip_stale_write(meeting_id)

          CalendarEventMapping.recorded?(meeting) ->
            Logger.info("Meeting already has a calendar mapping, switching to update",
              meeting_id: meeting_id,
              provider_identifier: calendar_event_identifier(meeting)
            )

            update(meeting_id, attempt, opts)

          true ->
            create_event_for_meeting(meeting, meeting_id, attempt, opts)
        end

      {:error, :not_found} ->
        Logger.warning("Attempted to create calendar event for non-existent meeting",
          meeting_id: meeting_id
        )

        {:error, :meeting_not_found}
    end
  end

  @doc """
  Updates the calendar event for the given meeting, wherever the host has moved
  it, and recreates one that was deleted. Does nothing for a meeting that no
  longer expects an event, nor for an event that is not where it was when
  nothing can tell whether it was moved or deleted: the host is asked to look.

  With `waited?: true` the write was held up, so the event is read first, to see
  whether the host has moved it meanwhile (`CalendarWriteTiming`).
  """
  @spec update(term(), pos_integer(), [option()]) :: :ok | :skipped | {:error, term()}
  def update(meeting_id, _attempt, opts \\ []) do
    case MeetingQueries.get_settled_meeting(meeting_id) do
      {:ok, meeting} ->
        ErrorTracking.put_context(user_id: meeting.organizer_user_id)

        if MeetingState.expects_calendar_event?(meeting),
          do: update_event_for_meeting(meeting, meeting_id, opts[:waited?] == true),
          else: skip_stale_write(meeting_id)

      {:error, :not_found} ->
        {:error, :meeting_not_found}
    end
  end

  # The meeting was cancelled, or its slot voided or held again, after this
  # write was scheduled. Its event was deleted then, and a create, or an update
  # recreating the event it cannot find, would put the meeting back on the
  # calendar.
  defp skip_stale_write(meeting_id) do
    Logger.info("Meeting no longer expects a calendar event, skipping stale write",
      meeting_id: meeting_id
    )

    :skipped
  end

  defp update_event_for_meeting(meeting, meeting_id, waited?) do
    Logger.info("Updating calendar event",
      meeting_id: meeting_id,
      provider_identifier: calendar_event_identifier(meeting)
    )

    event_data =
      meeting
      |> CalendarEventBuilder.build_event_data(Meetings.people_for_calendar(meeting))
      |> Map.merge(MeetingProvisioning.booking_event_update_fields(meeting))

    meeting
    |> update_or_create_calendar_event(event_data, waited?)
    |> settle_if_unauthorized(meeting)
  end

  # An update or delete can be refused as unauthorised as a create can
  # (`handle_sync_failure/4`): a lost grant only a reconnect recovers, a login
  # the server may accept again, whose own reason is worth a retry, or a
  # calendar new bookings no longer go to, whose reason says that this one event
  # alone was not changed. The create that recreates a missing event names where
  # it was sent. Public for `Tymeslot.Meetings.CalendarEventReplacement`, whose
  # writes can meet it too.
  @doc false
  @spec settle_if_unauthorized(result, MeetingSchema.t()) ::
          result | {:error, CalendarManagement.write_refusal()}
        when result: term()
  def settle_if_unauthorized({:error, :unauthorized}, meeting),
    do: {:error, CalendarManagement.settle_refused_write(meeting)}

  def settle_if_unauthorized({:error, {:unauthorized, sent_to}}, meeting),
    do: {:error, CalendarManagement.settle_refused_write(meeting, sent_to)}

  def settle_if_unauthorized(result, _meeting), do: result

  @doc """
  Deletes the calendar event for the given meeting.

  An event the host has moved to another calendar is deleted there, and an
  already-deleted remote event counts as deleted. One in a calendar that may be
  another person's is left, and fails with `:event_calendar_not_ours`, for the
  host to be told. Without a meeting or a
  calendar integration there is nothing to delete, and a meeting that expects
  an event again keeps it.
  """
  @spec delete(term(), pos_integer()) :: :ok | :skipped | {:error, term()}
  def delete(meeting_id, _attempt) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, %{calendar_integration_id: nil} = meeting} ->
        ErrorTracking.put_context(user_id: meeting.organizer_user_id)

        Logger.info("No calendar integration linked, skipping calendar deletion",
          meeting_id: meeting_id
        )

        :skipped

      {:ok, meeting} ->
        ErrorTracking.put_context(user_id: meeting.organizer_user_id)

        if MeetingState.expects_calendar_event?(meeting) do
          # The meeting has become live again since this deletion was
          # scheduled (e.g. the attendee rebooked after a reschedule
          # request). Deleting now would strip the event of a meeting that
          # currently expects one — skip and let the live state stand.
          Logger.info(
            "Meeting now expects a calendar event, skipping stale deletion",
            meeting_id: meeting_id
          )

          :skipped
        else
          Logger.info("Deleting calendar event",
            meeting_id: meeting_id,
            provider_identifier: calendar_event_identifier(meeting)
          )

          meeting
          |> delete_event_for_meeting(meeting_id)
          |> settle_if_unauthorized(meeting)
        end

      {:error, :not_found} ->
        Logger.info("Meeting not found, skipping calendar deletion", meeting_id: meeting_id)
        :skipped
    end
  end

  # ---------------------------------------------------------------------------
  # Internal orchestration
  # ---------------------------------------------------------------------------

  defp calendar_event_identifier(meeting), do: CalendarEventMapping.event_identifier(meeting)

  defp update_or_create_calendar_event(meeting, event_data, waited?) do
    case update_existing_event(meeting, event_data, waited?) do
      {:error, :not_found} -> follow_or_recreate(meeting, event_data, waited?)
      result -> result
    end
  end

  defp follow_or_recreate(meeting, event_data, waited?) do
    case MovedCalendarEvent.follow(meeting) do
      {:ok, followed, address} ->
        retry_update_after_recovery(followed, Map.merge(event_data, address), waited?)

      :gone ->
        handle_missing_event(meeting.id, event_data, meeting)

      :left ->
        :skipped

      {:error, _reason} = error ->
        error
    end
  end

  defp update_existing_event(meeting, event_data, waited?) do
    with {:ok, event_data, outcome} <- CalendarWriteTiming.settle(meeting, event_data, waited?) do
      case CalendarEvents.update_event(calendar_event_identifier(meeting), event_data, meeting) do
        :ok ->
          record_successful_update(meeting, event_data, outcome)

        {:ok, _result} ->
          # Backward/forward compatibility if update returns tagged tuple
          record_successful_update(meeting, event_data, outcome)

        error ->
          error
      end
    end
  end

  defp record_successful_update(meeting, event_data, outcome) do
    Logger.info("Calendar event updated successfully", meeting_id: meeting.id)
    :ok = CalendarEventMapping.record_standing(meeting)
    CalendarEventCache.write_through_update(meeting, event_data)
    CalendarWriteTiming.written(meeting, event_data, outcome)
  end

  defp handle_missing_event(meeting_id, event_data, meeting) do
    Logger.info("Calendar event not found, creating new one", meeting_id: meeting_id)

    # Created as a first create would be, with the room its calendar carries
    # and in the booking's own calendar, since this may be the booking's first
    # event: an update that ran before the create finds nothing to update.
    # A room that was the missing event is gone too (`MissingEventRoom`).
    create_data =
      meeting
      |> MissingEventRoom.event_data(event_data)
      |> Map.merge(MeetingProvisioning.booking_event_video_fields(meeting))
      |> CalendarEventMapping.with_creation_key(meeting)

    case create_booking_event(create_data, meeting) do
      {:ok, created} ->
        keep_created_event(meeting, created, create_data)

      # The create's `If-None-Match: *` found an event at this UID after all:
      # between the update reporting it missing and this create, a concurrent
      # job for the same meeting wrote it. A booking whose video room arrives
      # quickly does exactly that, since the room enqueues this update while
      # the booking's own create is still in flight. The event exists now, so
      # the update that missed it can land. Retried once only: missing it a
      # second time is no longer that race.
      {:error, :precondition_failed} ->
        Logger.info("Calendar event appeared during recovery, retrying the update",
          meeting_id: meeting_id
        )

        retry_update_after_recovery(meeting, event_data, false)

      # No calendar is there to take an event, one its integration still lists.
      # As `:not_found` it would pass for an event already gone, which the
      # worker counts as done, over a booking that is in no calendar.
      {:error, :not_found} ->
        Logger.error("Booking calendar is gone, calendar event not written",
          meeting_id: meeting_id
        )

        {:error, :booking_calendar_unavailable}

      error ->
        error
    end
  end

  # A create or a search has just proved the event exists, so an update that
  # still reports it missing is not the absence the worker may count as done: the
  # booking moved and its calendar event did not. It is returned as its own
  # error, so the job retries and the owner hears of it once retries run out,
  # rather than the job succeeding over an event left at the old time.
  defp retry_update_after_recovery(meeting, event_data, waited?) do
    case update_existing_event(meeting, event_data, waited?) do
      {:error, :not_found} ->
        Logger.error("Calendar event exists but cannot be updated",
          meeting_id: meeting.id
        )

        {:error, :calendar_event_not_updatable}

      result ->
        result
    end
  end

  defp delete_event_for_meeting(meeting, meeting_id) do
    # The key finds an event whose create lost its answer: the meeting was
    # never told its id. The UID finds one the host has moved.
    opts = [
      {:creation_key, CalendarEventMapping.creation_key(meeting)}
      | MovedEvent.delete_opts(meeting)
    ]

    case delete_or_follow(meeting, opts) do
      {:error, :not_found} ->
        # A missing event is already the state a delete asks for.
        Logger.info("Calendar event already deleted", meeting_id: meeting_id)
        forget_deleted_event(meeting)

      # Not recorded as deleted: were the booking to come back, its event would
      # be written anew beside one that may still stand.
      {:error, :event_absence_unproven} ->
        Logger.warning("A cancelled booking's calendar event is nowhere to be found",
          meeting_id: meeting_id
        )

        CalendarEventCache.free_old_time(meeting)

      {:error, _reason} = error ->
        error

      # `:ok`; the `{:ok, _}` form only answers a single-occurrence delete.
      _deleted ->
        Logger.info("Calendar event deleted successfully", meeting_id: meeting_id)
        forget_deleted_event(meeting)
    end
  end

  defp delete_or_follow(meeting, opts) do
    with {:error, :not_found} <- delete_event(meeting, opts) do
      case MovedCalendarEvent.to_delete(meeting) do
        {:ok, found, address} -> delete_found(found, address ++ opts)
        :gone -> {:error, :not_found}
        :unproven -> {:error, :event_absence_unproven}
        :not_ours -> {:error, :event_calendar_not_ours}
        {:error, _reason} = error -> error
      end
    end
  end

  # The search has just found it, so a miss now does not say that it is gone.
  defp delete_found(meeting, opts) do
    with {:error, :not_found} <- delete_event(meeting, opts),
         do: {:error, :event_absence_unproven}
  end

  defp delete_event(meeting, opts),
    do: CalendarEvents.delete_event(calendar_event_identifier(meeting), meeting, opts)

  # The booking may come back, when its guest picks the new time the host has
  # asked for, and its event is then written anew without being looked for.
  defp forget_deleted_event(meeting) do
    :ok = CalendarEventMapping.record_deleted(meeting)
    CalendarEventCache.forget_deleted(meeting)
    CalendarEventCache.free_old_time(meeting)
  end

  defp create_event_for_meeting(meeting, meeting_id, attempt, opts) do
    Logger.info("Creating calendar event", meeting_id: meeting_id)

    # A room the booking's calendar carries goes on the event as it is
    # created, so no second write follows to add it, and the video job finds
    # it there (`MeetingProvisioning.booking_event_video_fields/1`).
    event_data =
      meeting
      |> CalendarEventBuilder.build_event_data(Meetings.people_for_calendar(meeting))
      |> Map.merge(MeetingProvisioning.booking_event_video_fields(meeting))
      |> CalendarEventMapping.with_creation_key(meeting)

    create_with_event_data(event_data, meeting, attempt, opts)
  end

  # Use the meeting context to create in the correct calendar
  defp create_with_event_data(event_data, %{id: meeting_id} = meeting, attempt, opts) do
    case create_booking_event(event_data, meeting) do
      {:ok, created} ->
        Logger.info("Calendar event created successfully", meeting_id: meeting_id)
        keep_created_event(meeting, created, event_data)

      # `If-None-Match: *` found an event already at this meeting's own UID, so
      # it is this booking's event, written by a concurrent update job (see
      # `handle_missing_event/3`). Retrying the create can only fail the same
      # way, and on the last attempt would email the owner a sync error for an
      # event that exists. Update it instead, from a fresh read of the meeting:
      # this job's copy may predate the video link the other job carried.
      {:error, :precondition_failed} ->
        Logger.info("Calendar event already exists, switching to update",
          meeting_id: meeting_id
        )

        update(meeting_id, attempt, opts)

      {:error, error_type} ->
        handle_create_event_error(error_type, meeting, meeting_id, attempt)
    end
  end

  # The meeting can be cancelled while its event is being created. Its deletion
  # waits for a write in flight, but not for as long as a slow provider may
  # take, and one that ran first found no event. It is asked for again here, now
  # that the meeting carries the event it is to delete.
  defp keep_created_event(meeting, created, event_data) do
    with :ok <- MissingEventRoom.record(meeting, created),
         :ok <- CalendarWriteTiming.written(meeting, event_data, :booked),
         {:ok, current} <- MeetingQueries.get_meeting(meeting.id) do
      CalendarEventCache.cache_created(current, created, event_data)

      if MeetingState.expects_calendar_event?(current),
        do: :ok,
        else: delete_unexpected_event(current)
    else
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp delete_unexpected_event(meeting) do
    Logger.info("Meeting no longer expects the calendar event just created, deleting it",
      meeting_id: meeting.id
    )

    Meetings.cancel_calendar_event(meeting)
  end

  # Google decides per calendar which conferences an event may carry, and
  # refuses the whole event for one it does not allow. The booking still
  # needs its event: it is created without the Meet, and the video job makes
  # a Meet of its own once it stops waiting for one on the event. Any other
  # refusal is the event's own, and is not met by writing it again.
  defp create_booking_event(event_data, meeting) do
    case CalendarEvents.create_event(event_data, meeting) do
      {:error, :conference_refused} when is_map_key(event_data, :conference_data) ->
        Logger.warning("Calendar refused the event's Meet conference, creating it without one",
          meeting_id: meeting.id
        )

        event_data
        |> Map.delete(:conference_data)
        |> create_booking_event(meeting)

      {:error, :conference_refused} ->
        {:error, :refused}

      result ->
        result
    end
  end

  # No calendar to write to is not a sync failure: the owner is never emailed
  # about it, and the worker ends the job without retrying.
  defp handle_create_event_error(error_type, meeting, meeting_id, attempt) do
    if CalendarEvents.no_calendar_error?(error_type),
      do: {:error, error_type},
      else: handle_sync_failure(error_type, meeting, meeting_id, attempt)
  end

  defp handle_sync_failure(error_type, meeting, meeting_id, attempt) do
    case error_type do
      # Waited out by the worker, which tells the owner itself if the wait
      # runs out on the last attempt (`notify_create_abandoned/2`).
      waiting
      when waiting in [:rate_limited, :circuit_open, :server_unresponsive, :oauth_client_rejected] ->
        {:error, waiting}

      # A rate limit that named its wait (`OAuthBase`), waited out the same way.
      {:rate_limited, seconds} = waiting when is_integer(seconds) ->
        {:error, waiting}

      # The connection may not write events (a read-only Google grant, say):
      # discarded by the worker, so the owner is asked to reconnect now. A
      # password calendar's refused login is retried like any other failure. A
      # connection flagged before and a calendar no later booking goes to send
      # no such email, so the owner is told about this event here.
      {:unauthorized, sent_to} ->
        case CalendarManagement.settle_refused_write(meeting, sent_to) do
          :unauthorized ->
            {:error, :unauthorized}

          reason when reason in [:access_refused, :former_calendar_refused] ->
            CalendarSyncFailure.notify_owner(meeting, reason)
            {:error, reason}

          reason ->
            retry_or_notify(reason, meeting, meeting_id, attempt)
        end

      {:connection_failed, _details} ->
        {:error, :connection_failed}

      # The calendar the meeting was booked into has left its integration's list
      # (`ClientManager` explains why no other calendar stands in for it). The
      # worker does not retry, since only the calendar coming back would change
      # the outcome, so the owner is told now.
      :booking_calendar_unavailable ->
        Logger.error("Booking calendar no longer listed, calendar event not created",
          meeting_id: meeting_id
        )

        CalendarSyncFailure.notify_owner(meeting, :booking_calendar_unavailable)
        {:error, :booking_calendar_unavailable}

      # Declined outright, so the worker ends the job now rather than on the
      # fifth attempt, and the owner hears of it now too.
      :refused ->
        notify_refused(meeting)
        {:error, :refused}

      {:refused, _reason} = refusal ->
        notify_refused(meeting)
        {:error, refusal}

      reason ->
        retry_or_notify(reason, meeting, meeting_id, attempt)
    end
  end

  defp notify_refused(meeting) do
    Logger.error("Calendar refused the event", meeting_id: meeting.id)
    CalendarSyncFailure.notify_owner(meeting, :refused)
  end

  defp retry_or_notify(reason, meeting, meeting_id, attempt) do
    Logger.error("Failed to create calendar event",
      meeting_id: meeting_id,
      reason: reason
    )

    if attempt >= 5 do
      CalendarSyncFailure.notify_owner(meeting, reason)
    end

    {:error, reason}
  end
end
