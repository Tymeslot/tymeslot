defmodule Tymeslot.Workers.CalendarEventWorker do
  @moduledoc """
  Oban worker for handling calendar event creation and updates with intelligent retry logic.

  This worker handles:
  - Async creation of calendar events in CalDAV servers
  - Smart retry logic with progressive backoff
  - What each failure means for the job (`CalendarEventWorker.Verdict`)
  - Timeouts for CalDAV operations
  - Telling the calendar's owner of a write given up on, except a refused
    create, which `CalendarEventSync` reports itself

  A job's five attempts span about 18 minutes: up to 90s each, with 30s, 60s,
  120s and 180s between them. Waiting for a calendar that is down spends none
  of them, and comes first: an update, a replacement and a deletion wait for
  about six hours (`CalendarEventWorker.OutageWait`), a create for as long as
  its provider's failures ask, up to about two. None waits past the start of the
  meeting.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 5,
    # Before every sync of a calendar, which share this queue.
    priority: 1

  alias Tymeslot.Availability
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.WriteDeadline
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Jobs
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.CalendarChangeFailure
  alias Tymeslot.Meetings.CalendarEventBuilder
  alias Tymeslot.Meetings.CalendarEventReplacement
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.Bounded
  alias Tymeslot.Workers.CalendarEventWorker.OutageWait
  alias Tymeslot.Workers.CalendarEventWorker.Verdict
  alias Tymeslot.Workers.SnoozePolicy
  require Logger

  # How long to wait behind another write to the same event, and for how many
  # executions. A CalDAV round trip is a second or two, so a handful of short
  # waits covers an ordinary one; a write wedged behind a slow server stops
  # waiting and takes its chances rather than snoozing out of sight.
  #
  # The budget is measured in executions, genuine attempts included, so a job
  # on its first run gets seven waits (roughly 14 to 21 seconds) and a retry
  # gets correspondingly fewer; from the eighth attempt on it never waits.
  @write_wait_seconds 2
  @write_wait_jitter_seconds 1
  @max_write_waits 8

  @doc """
  Performs the calendar event operation based on the action specified.
  """
  @behaviour ExpectedJobOutcome

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do: reason in Verdict.expected_discards() or reason == ReauthHandling.discard_reason()

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"action" => action, "meeting_id" => meeting_id}, attempt: attempt} = job
      ) do
    Logger.metadata(job_id: job.id, attempt: attempt)

    case wait_behind_earlier_write(job, meeting_id) do
      {:snooze, seconds} -> {:snooze, seconds}
      :go -> run(action, meeting_id, job, attempt)
    end
  end

  # Every "wait for the calendar to recover" verdict (a timeout, an open
  # breaker, an unresponsive server, a failed connection, a rate limit) is a
  # snooze, and from Oban 2.24 a snooze costs no attempt, so without a bound a
  # calendar that never recovers keeps the booking's job alive for ever and
  # its owner is never told. For a create, twelve runs is anything from about
  # twenty minutes (two-minute waits on an open breaker) to two hours
  # (ten-minute waits on an unresponsive server), and for a change to an event
  # about six (`OutageWait`); past it each run fails and spends an attempt.
  #
  # None of those verdicts reaches the owner email `CalendarEventSync` sends
  # for a persistent create failure, so a create that spends its last attempt
  # this way sends it here (`tell_owner_if_given_up/3`): otherwise the booking's
  # calendar entry is lost with only an operator alert to show for it.
  @max_recovery_snoozes 12
  @recovery_exhausted "Calendar server did not recover within the maximum wait"

  defp run(action, meeting_id, job, attempt) do
    {verdict, failure} = run_unbounded(action, meeting_id, job, attempt)

    verdict
    |> OutageWait.pace(job, @recovery_exhausted)
    |> bound_wait(job)
    |> tap(&tell_owner_if_given_up(&1, failure, job))
  end

  # Every write to this provider is refused until the operator fixes the OAuth
  # app, which takes longer than the bound above allows a server. The refusal
  # itself was reported where it was met; the booking given up on is reported
  # as one a server never recovered for. No wait lasts past the start of the
  # meeting, when its owner could no longer be told in time.
  defp bound_wait(:wait_for_operator, job) do
    case SnoozePolicy.wait_for_operator(job, &OutageWait.time_for?(job, &1)) do
      {:snooze, _seconds} = snooze -> snooze
      :exhausted -> {:error, @recovery_exhausted}
    end
  end

  defp bound_wait(result, job) do
    SnoozePolicy.bound(result, job,
      max_snoozes: @max_recovery_snoozes,
      reason: @recovery_exhausted
    )
  end

  # The owner hears once of a write that will not be made: as the job ends, or
  # as its last attempt fails. A change queued for the next CalDAV sync may
  # still be made.
  defp tell_owner_if_given_up(result, failure, %Oban.Job{args: args} = job) do
    if given_up?(result, job) do
      %{"action" => action, "meeting_id" => meeting_id} = args

      if action == "create" and result == {:error, @recovery_exhausted},
        do: CalendarEventSync.notify_create_abandoned(meeting_id, @recovery_exhausted)

      with {:lost, reason} <- failure,
           do: CalendarChangeFailure.report(args, reason)
    end

    :ok
  end

  defp given_up?({:discard, _reason}, _job), do: true

  defp given_up?({:error, _reason}, %Oban.Job{attempt: attempt, max_attempts: max_attempts}),
    do: attempt >= max_attempts

  defp given_up?(_result, _job), do: false

  # The verdict on the write, and what became of one that failed: `:lost` with
  # the reason, unless it is `:queued` for the next CalDAV sync.
  defp run_unbounded(action, meeting_id, job, attempt) do
    timeout_ms = WriteDeadline.ms()

    case Bounded.run(fn -> dispatch_action(action, meeting_id, job, attempt) end, timeout_ms) do
      {:ok, result} ->
        handle_result(result, job)

      {:exit, reason} ->
        Logger.error("Calendar operation crashed",
          action: action,
          meeting_id: meeting_id,
          reason: LogFormat.reason(reason)
        )

        message = "Calendar operation crashed: #{LogFormat.reason(reason)}"
        {{:error, message}, {:lost, message}}

      :timeout ->
        Logger.error("Calendar operation timed out",
          action: action,
          meeting_id: meeting_id,
          timeout_ms: timeout_ms
        )

        # Snooze instead of error to give the server recovery time before
        # the next attempt, especially important before the final attempt.
        {{:snooze, 300}, keep_or_lose(job, :timeout)}
    end
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, [30, 60, 120, 180])

  # ---------------------------------------------------------------------------
  # One write at a time per event
  # ---------------------------------------------------------------------------

  # Oban's `unique` keeps a queued write from repeating one that has not begun,
  # but nothing holds back a write that arrives while another is in flight —
  # this queue runs ten at a time. Two conditional PUTs against one event
  # cannot both win: the loser's `If-Match` names an ETag the winner has
  # already replaced, and the server answers 412.
  #
  # That costs the newer write, which is the one carrying whatever prompted it.
  # Approving a booking with a video meeting does exactly this: the approval's
  # update is still talking to the server when the room is created, and the
  # update that would carry the link collides with it. The host's entry then
  # sits without the link until the offline queue replays the write on its next
  # sync cycle, up to fifteen minutes later.
  #
  # Waiting is also what makes the write correct. A job that starts after the
  # one in flight has finished reads the meeting again, and so writes the video
  # link, the new title, the answer that changed — whatever landed while the
  # other write was on the wire.
  #
  # Only a job that *started* earlier is waited for, so of any two jobs exactly
  # one waits and the queue always moves.
  defp wait_behind_earlier_write(%Oban.Job{id: id, attempted_at: %DateTime{}} = job, meeting_id)
       when is_integer(id) do
    if Jobs.earlier_job_executing?(__MODULE__, %{"meeting_id" => meeting_id}, job) do
      case SnoozePolicy.snooze_or_exhaust(SnoozePolicy.executions(job),
             max_snoozes: @max_write_waits,
             base_seconds: @write_wait_seconds,
             jitter_seconds: @write_wait_jitter_seconds
           ) do
        {:snooze, seconds} ->
          Logger.info("Another write to this event is in flight, waiting",
            meeting_id: meeting_id,
            snooze_seconds: seconds
          )

          {:snooze, seconds}

        # Out of patience rather than out of options: run, and let the 412 path
        # hand the write to the offline queue if the other one is still there.
        :exhausted ->
          :go
      end
    else
      :go
    end
  end

  # `Oban.Testing.perform_job/3` builds a job that was never inserted, so there
  # is no queue for it to be behind.
  defp wait_behind_earlier_write(_job, _meeting_id), do: :go

  defp dispatch_action(action, meeting_id, %Oban.Job{args: args} = job, attempt) do
    opts = [waited?: held_up?(job, meeting_id)]

    case {action, args} do
      {"create", _args} ->
        CalendarEventSync.create(meeting_id, attempt, opts)

      {"update", _args} ->
        CalendarEventSync.update(meeting_id, attempt, opts)

      {"delete", _args} ->
        CalendarEventSync.delete(meeting_id, attempt)

      {"replace", %{"event_id" => id}} ->
        CalendarEventReplacement.replace(meeting_id, id, attempt, args["event_ical_uid"], opts)

      _unknown ->
        {:discard, "Unknown action: #{action}"}
    end
  end

  # Whether the host has had time to change the event since the calendar was last
  # to be written: this job has run before, or an older one it overtakes has.
  defp held_up?(job, meeting_id) do
    ran_before?(job) or
      Jobs.older_job_waiting?(__MODULE__, %{"meeting_id" => meeting_id}, job)
  end

  # A snooze takes the attempt back, and leaves its own count.
  defp ran_before?(%Oban.Job{attempt: attempt}) when attempt > 1, do: true

  defp ran_before?(%Oban.Job{meta: %{"snoozed" => snoozed}}) when is_integer(snoozed),
    do: snoozed > 0

  defp ran_before?(_job), do: false

  # Private functions

  defp handle_result(result, job) do
    case result do
      :ok ->
        tidy_after_write(job)
        drop_overtaken_writes(job)
        {:ok, nil}

      # The booking was not written, so a write another job queued is still to
      # be made.
      :skipped ->
        {:ok, nil}

      {:error, reason} ->
        handle_failure(reason, nil, job)

      {:error, reason, message} when is_binary(message) ->
        handle_failure(reason, message, job)

      {:discard, reason} ->
        {{:discard, reason}, nil}

      _unexpected ->
        Logger.error("Unexpected result from calendar job", result: result)
        {{:error, "Unexpected result"}, {:lost, :unexpected_result}}
    end
  end

  defp handle_failure(reason, message, job) do
    failure = keep_or_lose(job, reason)
    {Verdict.of(reason, job, message), failure}
  end

  defp keep_or_lose(job, reason) do
    case tag_for_offline_queue(job, reason) do
      :ok -> :queued
      :ignored -> {:lost, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Offline queue integration (CalDAV only)
  # ---------------------------------------------------------------------------

  # Errors a later retry cannot recover are never tagged: they would only
  # keep a dead row in the queue forever.
  defp tag_for_offline_queue(%Oban.Job{args: args}, error_type) do
    action = args["action"]
    meeting_id = args["meeting_id"]

    with true <- CalendarEvents.queueable_error?(error_type),
         {:ok, meeting} <- MeetingQueries.get_meeting(meeting_id),
         action_atom when action_atom in [:create, :update, :delete] <- action_to_atom(action) do
      event_data =
        CalendarEventBuilder.build_event_data(meeting, Meetings.people_for_calendar(meeting))

      QueueWiring.tag(meeting, action_atom, event_data)
    else
      _other -> :ignored
    end
  end

  # A successful write clears the meeting's offline queue tag and, for a
  # create, invalidates the organiser's availability cache.
  defp tidy_after_write(%Oban.Job{args: %{"action" => action, "meeting_id" => meeting_id}}) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        QueueWiring.clear(meeting, nil)
        maybe_invalidate_availability_cache(action, meeting)

      # Its event is gone too, so nothing is left behind.
      {:error, :not_found} when action == "delete" ->
        :ok

      # Deleted while the write was in flight: the calendar now holds an
      # event for a booking that no longer exists.
      {:error, reason} ->
        Logger.warning("Meeting gone after a successful calendar write",
          meeting_id: meeting_id,
          action: action,
          reason: reason
        )
    end
  end

  # A create or an update still waiting out an outage carries nothing this
  # write did not, yet it would write the event again up to an hour later, and
  # keeps a change the host has made to it since from being noticed until then.
  # A create, which only updates an event that is there, is always dropped. An
  # update is, unless it is recent enough to have taken in one asked for after
  # this run read the booking (Oban's `unique`): that one is still to be made.
  defp drop_overtaken_writes(%Oban.Job{
         args: %{"action" => action, "meeting_id" => meeting_id},
         attempted_at: %DateTime{} = started
       })
       when action in ["create", "update", "replace"] do
    asked_before = DateTime.add(started, -CalendarEventScheduler.unique_period(), :second)

    for {waiting, before} <- [{"create", started}, {"update", asked_before}] do
      args = %{"action" => waiting, "meeting_id" => meeting_id}
      Jobs.delete_older_jobs(__MODULE__, args, before)
    end

    :ok
  end

  defp drop_overtaken_writes(_job), do: :ok

  defp action_to_atom("create"), do: :create
  defp action_to_atom("update"), do: :update
  defp action_to_atom("delete"), do: :delete
  defp action_to_atom(_other), do: nil

  # A successful "create" write has just added a busy block to the
  # organiser's calendar; invalidate their availability cache so the next
  # booking-page load reflects it immediately rather than the cached window
  # from before the event existed. "update"/"delete" don't shift what counts
  # as busy in a way booking-page callers observe, so this is create-only.
  defp maybe_invalidate_availability_cache("create", meeting),
    do: Availability.changed(meeting.organizer_user_id)

  defp maybe_invalidate_availability_cache(_action, _meeting), do: :ok
end
