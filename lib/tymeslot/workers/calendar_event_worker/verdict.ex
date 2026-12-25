defmodule Tymeslot.Workers.CalendarEventWorker.Verdict do
  @moduledoc """
  What `Tymeslot.Workers.CalendarEventWorker` does about a calendar write that
  failed: end the job, retry it on its backoff, or wait for the calendar.

  A wait is a snooze, which costs no attempt, or `:wait_for_operator` for a
  refusal of this deployment's OAuth app. How long waits may go on is the
  worker's to bound.
  """

  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Shared.RetryAfterMessage
  alias Tymeslot.Workers.RetryHelpers
  alias Tymeslot.Workers.SnoozePolicy

  require Logger

  @type t ::
          :ok
          | {:discard, String.t()}
          | {:error, term()}
          | {:snooze, pos_integer()}
          | :wait_for_operator

  @meeting_gone "Meeting not found"
  @queued_for_replay "Conflicting server-side change; queued for offline replay"
  @no_calendar "No calendar to write the event to"
  @booking_calendar_unavailable "The calendar the meeting was booked into is no longer listed"
  @former_calendar_refused "A calendar new bookings no longer go to refused the write"
  @calendar_not_ours "The event is in a calendar that may be another person's"

  @doc """
  The discards that are an ordinary end of the job: the meeting is gone, a
  conflicting write was handed to the offline queue, or only the owner can fix
  the integration, by reconnecting or by bringing back the calendar the
  booking was made in, or delete an event Tymeslot has no right to. A calendar
  refusing authentication is not one.
  """
  @spec expected_discards() :: [String.t()]
  def expected_discards,
    do: [
      @meeting_gone,
      @queued_for_replay,
      @no_calendar,
      @booking_calendar_unavailable,
      @former_calendar_refused,
      @calendar_not_ours
    ]

  @doc """
  The verdict on a write that failed with `reason`, and with `message` where
  the provider sent one.
  """
  @spec of(term(), Oban.Job.t(), String.t() | nil) :: t()
  def of(reason, job, message \\ nil)

  # A rate limit that said how long to wait (see `OAuthBase`).
  def of({:rate_limited, seconds}, job, _message) when is_integer(seconds),
    do: wait_out_rate_limit(job, RetryAfterMessage.encode(seconds))

  def of(:rate_limited, job, message), do: wait_out_rate_limit(job, message)

  # The organiser has no calendar Tymeslot can write to (none connected, or the
  # one the meeting named is gone). Retrying cannot change that, so the job ends
  # here rather than failing through every attempt.
  def of(reason, job, _message) do
    if CalendarEvents.no_calendar_error?(reason) do
      Logger.info("No calendar to write to, skipping calendar event job",
        action: job.args["action"],
        meeting_id: job.args["meeting_id"]
      )

      {:discard, @no_calendar}
    else
      settle(reason, job)
    end
  end

  defp settle(refused, _job) when refused in [:unauthorized, :access_refused] do
    Logger.error("Calendar authentication failed, discarding job")
    {:discard, "Authentication failed"}
  end

  # Logged where it was settled (`Calendar.Management.settle_refused_write/2`),
  # with nothing flagged: only this event is affected.
  defp settle(:former_calendar_refused, _job),
    do: {:discard, @former_calendar_refused}

  # Whose calendar it is does not change with another attempt.
  defp settle(:event_calendar_not_ours, _job), do: {:discard, @calendar_not_ours}

  # The provider understood the write and declined it (a 400, 409 or 422, see
  # `ApiResponse`): the same request is declined on every attempt, so retrying
  # only spends requests and delays telling the owner.
  defp settle(:refused, job) do
    Logger.error("Calendar refused the write, discarding job", action: job.args["action"])
    {:discard, "Calendar refused the request"}
  end

  # The same verdict on a password calendar (`Calendar.PermanentRefusal`). A
  # CalDAV write is queued for replay all the same, so a permission given back
  # still recovers it.
  defp settle({:refused, _reason}, job), do: settle(:refused, job)

  defp settle(:not_found, job) do
    # Event doesn't exist, check if it's OK based on action
    action = job.args["action"]

    if action in ["update", "delete"] do
      Logger.info("Calendar event not found, considering success", action: action)
      :ok
    else
      {:error, :not_found}
    end
  end

  defp settle(:booking_calendar_unavailable, job) do
    Logger.warning("Booking calendar no longer listed, discarding job",
      action: job.args["action"]
    )

    {:discard, @booking_calendar_unavailable}
  end

  defp settle(:meeting_not_found, _job) do
    Logger.error("Meeting not found, discarding job")
    {:discard, @meeting_gone}
  end

  defp settle(:precondition_failed, %Oban.Job{args: %{"action" => "update"}}) do
    # A 412 means the server's ETag no longer matches the one we sent: someone
    # else changed the event. Replaying the identical conditional PUT cannot
    # resolve that — it fails the same way on every attempt, and spends the
    # job's remaining attempts to arrive at a permanent-failure alert.
    #
    # The write is not lost. The worker has already marked the
    # cache row `locally_modified`, and `CalDAV.OfflineQueue` replays it on the
    # next sync cycle under the row's conflict policy — `:keep_local` for events
    # Tymeslot owns, which force-writes and actually settles the conflict.
    Logger.info("Calendar event changed on the server, handing the write to the offline queue")

    {:discard, @queued_for_replay}
  end

  defp settle(:precondition_failed, _job) do
    # Only an update may hand a 412 to the offline queue. A create that finds an
    # event already at its UID has switched to an update inside
    # `CalendarEventSync`, so a 412 surfacing here is that update's conflict
    # still being carried as a create, and the queue replays creates without a
    # conflict policy: it would 412 again on every sync cycle without ever
    # alerting anyone. Keep the ordinary retry path, whose exhaustion still
    # surfaces the problem.
    {:error, :precondition_failed}
  end

  defp settle(:circuit_open, _job) do
    # The host circuit breaker is open — the CalDAV server is unreachable right now.
    # Snooze for the circuit recovery timeout (2 min for caldav/zimbra) so the breaker
    # has time to transition to half-open before the next attempt, rather than burning
    # retry slots against a still-open circuit.
    {:snooze, 120}
  end

  defp settle(:server_unresponsive, _job) do
    # A CalDAV server accepted the TCP connection but did not respond within
    # the write deadline, or an Exchange server said that something it depends
    # on is offline. Retrying a wedged CalDAV server is actively harmful: each
    # mid-flight interruption can leave the server holding a stale file lock,
    # worsening whatever is slowing it down (a backup, a GC pause, another
    # client's lock). A snooze costs no attempt, so it is `run/4`'s bound that
    # ends the wait.
    Logger.warning("Calendar server unresponsive on write, snoozing 10 minutes")

    {:snooze, 600}
  end

  defp settle(:oauth_client_rejected, _job), do: :wait_for_operator

  defp settle(:connection_failed, _job) do
    # Network issues - use longer backoff
    # Retry in 1 minute
    {:snooze, 60}
  end

  # Anything else is retried on the job's backoff.
  defp settle(reason, _job), do: {:error, reason}

  defp wait_out_rate_limit(job, message) do
    # Honour a provider-supplied Retry-After, from this error or the last one.
    # Without one, the fallback is paced by executions rather than
    # `job.attempt`, so a provider that keeps rate limiting is backed off
    # further each time rather than being retried every minute forever: from
    # Oban 2.24 a snooze no longer advances `attempt`.
    retry_after =
      RetryAfterMessage.parse(message) ||
        RetryHelpers.parse_retry_after_from_last_error(job)

    snooze_seconds =
      RetryHelpers.clamp_retry_after(retry_after,
        min: 10,
        max: 600,
        default: min(300, 60 * SnoozePolicy.executions(job))
      )

    Logger.warning("Calendar service rate limited, snoozing", snooze_seconds: snooze_seconds)
    {:snooze, snooze_seconds}
  end
end
