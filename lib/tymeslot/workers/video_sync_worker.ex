defmodule Tymeslot.Workers.VideoSyncWorker do
  @moduledoc """
  Oban worker that syncs a meeting's provider-side video room (e.g. Zoom) after
  the booking changes.

  Reschedule and cancellation must update or delete the scheduled meeting on the
  video provider so its start time/duration stay in step with the booking and so
  cancelled meetings don't linger in the organiser's account. The provider call
  is a network request that can fail transiently (Zoom 5xx/429), so — like
  calendar sync — it runs here through Oban with retries rather than inline as a
  single best-effort attempt.

  Providers without a server-side meeting object (Google Meet, MiroTalk,
  Custom) resolve to `:ok` immediately, so enqueuing for them is a cheap no-op.
  So does a room that is the booking's own calendar event (a Teams meeting on
  the booking's Outlook event, or the Meet conference Google made for its
  Google event), which calendar sync keeps in step instead.

  The meeting is re-read on every attempt so the provider always receives the
  current times — never stale args captured at enqueue time. A meeting that no
  longer carries a video room (or vanished entirely) is treated as already
  synced and the job is discarded. A change made while a job is running gets a
  job of its own, which waits for that one to finish
  (`Tymeslot.Workers.VideoSync.InFlight`).

  The same sync serves the rooms of events created on the dashboard calendar
  grid, which no meeting holds. Those are recorded by
  `Tymeslot.CalendarGrid.EventVideoRooms` and enqueued with
  `enqueue_event_room/2`; a delete removes the record once the room is gone.
  Such a room's integration is resolved as a meeting's is, from its recorded
  provider when the link is gone. An `"expire"` or `"orphan"` job first asks
  the calendar whether the event is really over, or gone: it may have moved.

  A room no record holds at all is deleted by its provider id through
  `enqueue_room_delete/3`: the Zoom meeting a calendar grid event's video
  change replaced, or one whose grid event was deleted.

  ## Releasing a room the meeting no longer owns

  A reschedule that moves a meeting to a different location detaches its room
  in the same write that changes the location, so the meeting never advertises
  a join link for a place it is no longer held. The room still exists on the
  provider and nothing on the meeting points at it any more, so a `"release"`
  job (`enqueue_release/1`) carries the room's identity in its own args instead of
  re-reading the meeting.

  That makes the job the room's only record. A cancelled meeting that could
  not reach its provider is retried nightly by
  `Tymeslot.Workers.OrphanedVideoRoomScanWorker`, because the meeting row still
  holds the room; a released room has no row to scan. So where a delete would
  give up, a release snoozes a day at a time for up to two weeks before it
  gives up loudly: when no integration is left to reach the room with, when
  the provider refuses the one there is, and when an outage of the provider
  outlasts the job's ordinary retries and waits.

  A room deleted by its provider id is in the same position, and so are the
  update and delete of a grid event's room, which nothing queues again. They
  wait in the same way.
  """

  use Oban.Worker,
    queue: :video_rooms,
    max_attempts: 5,
    priority: 2

  import Tymeslot.Integrations.Video.EventRoom, only: [is_event_room: 2]

  alias Tymeslot.CalendarGrid
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.IntegrationResolver
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.SnoozePolicy
  alias Tymeslot.Workers.VideoRoom.ErrorPolicy
  alias Tymeslot.Workers.VideoSync.Discards
  alias Tymeslot.Workers.VideoSync.InFlight
  alias Tymeslot.Workers.VideoSync.Target

  require Logger

  # The `Discards` key for each refusal only a reconnection puts right.
  @refusal_discards %{
    insufficient_scope: :scope_insufficient,
    unauthorized: :credentials_refused
  }

  # A room left out of step for good. Worded apart from the refusal itself,
  # which no job is recorded for (`ErrorTracking.ObanOutcomes`).
  @operator_wait_exhausted "Video provider still refuses the app after the maximum wait"

  # The actions that delete the provider room.
  @removals ["delete", "release"]

  @doc """
  Enqueues a video-room sync job for a meeting.

  `action` is `"update"` (reschedule) or `"delete"` (cancellation, or a room
  that has outlived its meeting). Duplicate scheduling within the uniqueness
  window resolves to `{:ok, :already_scheduled}`.
  """
  @spec enqueue(String.t(), String.t()) :: {:ok, atom()} | {:error, term()}
  def enqueue(meeting_id, action) when is_binary(meeting_id) and action in ["update", "delete"],
    do: insert_job(%{"meeting_id" => meeting_id, "action" => action}, [:meeting_id, :action])

  @doc """
  Enqueues a video-room sync job for the room of a calendar grid event, by the
  id of its `Tymeslot.CalendarGrid.EventVideoRoomSchema` record.

  `action` is `"update"` (the event moved), `"delete"` (the event was
  deleted), `"expire"` (the room seems to have outlived its event) or
  `"orphan"` (the event seems deleted in a calendar client); the job confirms
  either before deleting the room.
  """
  @spec enqueue_event_room(pos_integer(), String.t()) :: {:ok, atom()} | {:error, term()}
  def enqueue_event_room(room_id, action)
      when is_integer(room_id) and action in ["update", "delete", "expire", "orphan"],
      do: insert_job(%{"event_room_id" => room_id, "action" => action}, [:event_room_id, :action])

  @doc """
  Enqueues the delete of a room no record holds, by the id its provider knows
  it by, on the video integration `video_integration_id` of `user_id`.

  For a calendar grid event's room that `Tymeslot.CalendarGrid.EventVideoRooms`
  does not record, whose id was parsed exactly out of its join link (a Zoom
  meeting's). A provider that no longer has the room counts as done, and so
  does an integration that has gone, since nothing can reach the room then.
  """
  @spec enqueue_room_delete(pos_integer(), pos_integer(), String.t()) ::
          {:ok, atom()} | {:error, term()}
  def enqueue_room_delete(user_id, video_integration_id, room_id)
      when is_integer(user_id) and is_integer(video_integration_id) and is_binary(room_id) and
             room_id != "" do
    insert_job(
      %{
        "user_id" => user_id,
        "video_integration_id" => video_integration_id,
        "room_id" => room_id,
        "action" => "delete"
      },
      [:video_integration_id, :room_id, :action]
    )
  end

  @doc """
  Enqueues deletion of the provider room `meeting` holds, for a meeting that
  is about to stop holding it (see the module doc). Called through
  `Tymeslot.Meetings.VideoRoomRelease.release/1`, which first sends a room on
  the booking's own calendar event to calendar sync instead.

  Pass the meeting as it was *before* the room was detached: the room id, its
  provider, and the integration that created it are copied into the job, since
  the meeting will no longer carry them when the job runs. Keyed by room, so
  two rooms released from the same meeting in quick succession are both
  deleted.
  """
  @spec enqueue_release(map()) :: {:ok, atom()} | {:error, term()}
  def enqueue_release(%{id: meeting_id, video_room_id: room_id} = meeting)
      when is_binary(meeting_id) and is_binary(room_id) do
    insert_job(
      %{
        "action" => "release",
        "meeting_id" => meeting_id,
        "room_id" => room_id,
        "room_ical_uid" => Map.get(meeting, :video_room_ical_uid),
        "video_provider" => meeting.video_provider,
        "video_integration_id" => meeting.video_integration_id,
        "organizer_user_id" => meeting.organizer_user_id
      },
      [:room_id, :action]
    )
  end

  # Uniqueness keys on the id of whatever the job acts on: keyed on an absent
  # `meeting_id`, every event room's jobs for one action would count as
  # duplicates, a released room is keyed by the room itself, and a room
  # deleted by its provider id is keyed by that id and its integration.
  #
  # A job already running is no duplicate: it read the times it sends as it
  # started, so a change made since needs a job of its own
  # (`VideoSync.InFlight`).
  defp insert_job(args, unique_keys) do
    job_changeset =
      new(args,
        queue: :video_rooms,
        priority: 2,
        unique: [
          period: 300,
          fields: [:args, :queue],
          keys: unique_keys,
          states: [:available, :scheduled, :retryable]
        ]
      )

    case Oban.insert(job_changeset) do
      {:ok, %{conflict?: true}} -> {:ok, :already_scheduled}
      {:ok, _job} -> {:ok, :scheduled}
      {:error, reason} -> {:error, reason}
    end
  end

  @behaviour ExpectedJobOutcome

  @impl ExpectedJobOutcome
  defdelegate expected_outcome?(reason), to: Discards, as: :expected?

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, [30, 60, 120, 180])

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    log_execution(job)
    with :go <- InFlight.wait(job), do: run(job)
  end

  # Matched first: a release job also carries the `meeting_id` it came from.
  defp run(%Oban.Job{args: %{"action" => "release"} = args} = job) do
    target = Target.released(args)

    case IntegrationResolver.resolve_for_meeting(released_resolvable(args)) do
      {:ok, integration_id} -> perform_action("release", target, integration_id, job)
      {:error, reason} -> wait_a_day(target, "release", reason, job)
    end
  end

  defp run(%Oban.Job{args: %{"event_room_id" => room_id, "action" => action}} = job) do
    case CalendarGrid.get_event_video_room(room_id) do
      {:ok, room} ->
        dispatch_event_room(action, room, job)

      {:error, :not_found} ->
        Logger.info("Calendar event video room gone before video sync, discarding",
          calendar_event_video_room_id: room_id
        )

        Discards.discard(:room_gone)
    end
  end

  defp run(
         %Oban.Job{
           args: %{
             "user_id" => user_id,
             "video_integration_id" => video_integration_id,
             "room_id" => room_id,
             "action" => "delete"
           }
         } = job
       ) do
    case Video.fetch_integration_for_user(video_integration_id, user_id) do
      {:ok, integration} ->
        perform_action("delete", Target.room(integration, room_id), video_integration_id, job)

      {:error, :not_found} ->
        Logger.info("Video integration gone before a room delete, discarding",
          video_integration_id: video_integration_id,
          room_ref: Redactor.fingerprint(room_id)
        )

        Discards.discard(:integration_gone)
    end
  end

  defp run(%Oban.Job{args: %{"meeting_id" => meeting_id, "action" => action}} = job) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        dispatch(action, meeting, job)

      {:error, :not_found} ->
        Logger.info("Meeting gone before video sync, discarding", meeting_id: meeting_id)
        {:discard, ErrorPolicy.discard_reason(:meeting_not_found)}
    end
  end

  # Snoozes are paced and bounded by how many times the job has run, which
  # `job.attempt` stopped counting in Oban 2.24.
  defp log_execution(job) do
    Logger.metadata(
      job_id: job.id,
      attempt: job.attempt,
      execution: SnoozePolicy.executions(job)
    )
  end

  # The integration id captured at enqueue time is only a hint. The row can be
  # deleted while the job waits, and unlike a meeting's foreign key nothing
  # nils the copy in the args, so a stale id would pin every attempt to an
  # integration that no longer exists. Dropping it lets `IntegrationResolver`
  # fall back to whichever integration the user now holds for the provider.
  defp released_resolvable(args) do
    user_id = args["organizer_user_id"]

    %{
      video_provider: args["video_provider"],
      organizer_user_id: user_id,
      video_integration_id: live_integration_id(args["video_integration_id"], user_id)
    }
  end

  defp live_integration_id(id, user_id) when is_integer(id) and is_integer(user_id) do
    case Video.fetch_integration_for_user(id, user_id) do
      {:ok, _integration} -> id
      {:error, :not_found} -> nil
    end
  end

  defp live_integration_id(_id, _user_id), do: nil

  # The room cannot be reached, for want of an integration or because its
  # provider does not answer, and nothing but this job would touch it later.
  defp wait_a_day(target, action, reason, job) do
    case SnoozePolicy.wait_for_days(job) do
      {:snooze, _seconds} = snooze ->
        Logger.warning(
          "Provider video room out of reach, trying again in a day",
          target.log ++
            [action: action, provider: target.provider, reason: LogFormat.reason(reason)]
        )

        snooze

      :exhausted ->
        Discards.unreachable(target, action, reason)
    end
  end

  defp dispatch_event_room(action, room, job) when action in ["expire", "orphan"] do
    confirmed =
      if action == "expire",
        do: CalendarGrid.confirm_event_video_room_expired(room),
        else: CalendarGrid.confirm_event_video_room_gone(room)

    if confirmed == :kept do
      Logger.info("Calendar event still uses its video room, keeping it",
        calendar_event_video_room_id: room.id
      )
    else
      dispatch_event_room("delete", room, job)
    end
  end

  # A grid event's own calendar event (an attached Teams meeting) is never
  # recorded; should one be, it goes with the event, as a booking's does.
  defp dispatch_event_room(
         action,
         %{room_id: room_id, provider_event_id: event_id} = room,
         job
       )
       when is_event_room(room_id, event_id),
       do: handle_result(:ok, action, Target.event_room(room), job)

  defp dispatch_event_room(action, room, job) do
    resolvable = %{
      video_integration_id: room.video_integration_id,
      organizer_user_id: room.user_id,
      video_provider: room.provider
    }

    case IntegrationResolver.resolve_for_meeting(resolvable) do
      {:ok, integration_id} ->
        perform_action(action, Target.event_room(room), integration_id, job)

      {:error, reason} ->
        Logger.warning(
          "Calendar event holds a provider video room but no video integration can reach it",
          calendar_event_video_room_id: room.id,
          action: action,
          provider: room.provider,
          reason: reason
        )

        Discards.discard(:unreachable)
    end
  end

  # Clause order matters: a meeting with no room at all is an ordinary no-op and
  # stays silent, whereas a meeting that holds a room nothing can reach is a
  # problem worth surfacing. Testing for the room first keeps the two apart.
  defp dispatch(_action, %{video_room_id: nil}, _job), do: Discards.discard(:no_room)
  defp dispatch(_action, %{organizer_user_id: nil}, _job), do: Discards.discard(:no_room)

  # A room that is the booking's own calendar event moves and goes with that
  # event, through calendar sync. Updating it here would race the calendar's
  # own write, and deleting it would delete the booking's event, so the
  # provider is left alone and only the local record converges.
  defp dispatch(
         action,
         %{video_room_id: room_id, provider_event_id: event_id} = meeting,
         job
       )
       when is_event_room(room_id, event_id),
       do: handle_result(:ok, action, Target.meeting(meeting), job)

  defp dispatch(action, meeting, job) do
    case IntegrationResolver.resolve_for_meeting(meeting) do
      {:ok, integration_id} ->
        perform_action(action, Target.meeting(meeting), integration_id, job)

      {:error, reason} ->
        Discards.unreachable(Target.meeting(meeting), action, reason)
    end
  end

  defp perform_action("update", target, integration_id, job) do
    result =
      Video.update_meeting_room(
        target.user_id,
        room_opts(target, integration_id) ++ Target.changes(target)
      )

    # A delete sees neither of the first two: `ProviderAdapter` counts a room
    # already gone as deleted.
    case result do
      {:error, :meeting_not_found} -> Target.not_found(target, integration_id)
      {:error, :meeting_unaccounted_for} -> Target.unaccounted_for(target)
      _other -> handle_result(result, "update", target, job)
    end
  end

  # A release is the same provider call as a delete; only what happens to the
  # local record afterwards differs (see `Target.clear/1`).
  defp perform_action(action, target, integration_id, job) when action in @removals do
    target.user_id
    |> Video.delete_meeting_room(room_opts(target, integration_id))
    |> handle_result(action, target, job)
  end

  defp room_opts(target, integration_id),
    do: [
      integration_id: integration_id,
      room_id: target.room_id,
      room_ical_uid: target.room_ical_uid
    ]

  # `ProviderAdapter` treats a missing remote meeting as deleted, so a delete
  # and the idempotent not-found case both arrive here as :ok. Anything else
  # is a genuine failure worth retrying via Oban's backoff.
  #
  # Clearing the room id after a delete is what makes "still holding a room id"
  # mean "cleanup has not happened yet", which both
  # `Tymeslot.Workers.OrphanedVideoRoomScanWorker` (released meetings) and
  # `Tymeslot.Workers.ExpiredVideoRoomCleanupWorker` (meetings that ended a while
  # ago) rely on to converge instead of re-deleting the same rooms nightly.
  defp handle_result(:ok, action, target, _job) when action in @removals,
    do: Target.clear(target)

  defp handle_result(:ok, _action, target, _job), do: Target.reached(target)

  # The integration's OAuth grant lacks the scope this action needs, or the
  # provider refused the stored credentials. Only the user reconnecting can fix
  # either, and the integration has been flagged for that, so retrying would
  # replay a guaranteed refusal, and on a self-hosted server such as Nextcloud
  # each one also counts against the server's brute-force protection for
  # Tymeslot's address. The job waits for the reconnection when nothing else
  # would do its work afterwards, and is discarded when something does.
  defp handle_result({:error, reason}, action, target, job)
       when reason in [:insufficient_scope, :unauthorized] do
    if redone_after_reconnect?(target, job) do
      Logger.error(
        "Video provider refused the integration, discarding job",
        target.log ++ [action: action, reason: reason]
      )

      Discards.discard(@refusal_discards[reason])
    else
      wait_a_day(target, action, reason, job)
    end
  end

  # Teams and Google Meet have flagged the integration for the 401 already.
  defp handle_result({:error, {:http_error, 401, _message}}, action, target, job),
    do: handle_result({:error, :unauthorized}, action, target, job)

  # The provider refused the change for a reason that repeats on every attempt,
  # such as a server that redirects or an account no longer allowed to change
  # the room. `ErrorPolicy` holds the same verdict for room creation.
  defp handle_result(
         {:error, {:configuration_error, _details} = reason},
         action,
         target,
         _job
       ) do
    Logger.error(
      "Video provider refused the change for good, discarding job",
      target.log ++ [action: action, reason: LogFormat.reason(reason)]
    )

    {:error, categorized} = ErrorPolicy.categorize(reason)
    {:discard, ErrorPolicy.discard_reason(categorized)}
  end

  # The provider's circuit breaker is open: every attempt made before it
  # recovers is refused instantly. Snooze past the recovery window, the same
  # policy `VideoRoomWorker` already applies, rather than burning one of this
  # job's five attempts on a call known to be refused.
  defp handle_result({:error, :circuit_open}, action, target, job) do
    :circuit_open
    |> ErrorPolicy.to_result(SnoozePolicy.executions(job), target.provider)
    |> outlast(:circuit_open, action, target, job)
  end

  # The provider refuses this deployment's own OAuth app, which the operator
  # has been told of. The room's grant still stands, so the change waits.
  defp handle_result({:error, :oauth_client_rejected}, action, target, job) do
    case SnoozePolicy.wait_for_operator(job) do
      {:snooze, seconds} = snooze ->
        Logger.warning(
          "Video provider refused the OAuth app, snoozing",
          target.log ++ [action: action, snooze_seconds: seconds]
        )

        snooze

      :exhausted ->
        outlast({:error, @operator_wait_exhausted}, :oauth_client_rejected, action, target, job)
    end
  end

  defp handle_result({:error, reason}, action, target, job) do
    case ErrorPolicy.categorize(reason) do
      # The provider is throttling Tymeslot. Retrying at once would only extend
      # the throttle, so the job snoozes on the growing interval room creation
      # uses, which costs no attempt, until the snooze budget is spent.
      # `categorize/1` recognises each shape providers report a 429 in.
      {:error, :rate_limited} ->
        :rate_limited
        |> ErrorPolicy.to_result(SnoozePolicy.executions(job))
        |> outlast(:rate_limited, action, target, job)

      _other ->
        Logger.warning(
          "Provider video sync failed",
          target.log ++ [action: action, reason: LogFormat.reason(reason)]
        )

        outlast({:error, reason}, reason, action, target, job)
    end
  end

  # What a failure comes to for this job. One that would end it, a discard or
  # the error of the last attempt, is waited out a day at a time when the job
  # is all that knows of the room: an outage of an afternoon would otherwise
  # leave the room with the provider for good.
  defp outlast({:snooze, _seconds} = snooze, _reason, _action, _target, _job), do: snooze

  defp outlast({:error, _reason} = error, _why, _action, _target, %{attempt: attempt} = job)
       when attempt < job.max_attempts,
       do: error

  defp outlast(ending, reason, action, target, job) do
    if redone_after_reconnect?(target, job),
      do: ending,
      else: wait_a_day(target, action, reason, job)
  end

  # Whether something else picks the work up when this job gives up on it.
  # A booking's room is updated by `Tymeslot.Integrations.Video.Reconnect` once
  # the integration is back, and one left undeleted is found again by the
  # nightly scans, as is a grid event's room that has outlived its event. A
  # grid event's own update or delete, and a room no record holds, are known
  # to this job alone.
  defp redone_after_reconnect?(%{kind: :meeting}, _job), do: true

  defp redone_after_reconnect?(%{kind: :event_room}, %{args: %{"action" => action}}),
    do: action in ["expire", "orphan"]

  defp redone_after_reconnect?(%{kind: kind}, _job) when kind in [:released, :room], do: false
end
