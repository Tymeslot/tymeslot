defmodule Tymeslot.Workers.VideoRoom.Recovery do
  @moduledoc """
  The long-tail recovery policy for video room creation.

  Ordinary retries are Oban's business: exponential backoff over the first few
  attempts, which covers a blip at the video provider. Past that the question
  stops being "retry sooner or later" and becomes "is there still time to get a
  join link in front of the attendees before they need it". That answer depends
  on the meeting rather than on the job, so it lives here rather than in the
  worker.

  ## The deadline is the earliest reminder, not the meeting start

  Reminder emails carry the join link, so a link written after the reminder went
  out is already too late even though the meeting has not started. The deadline
  is therefore the earliest reminder that will fire, falling back to the meeting
  start when a meeting has none, minus a small buffer so a reminder rendering at
  the same moment still picks the link up.

  Reminders come from the meeting when it carries its own, otherwise from its
  meeting type's configuration.

  ## Attempts are spread across the time that is left

  Rather than a fixed interval, each remaining attempt takes an even share of
  the time still available. A meeting an hour away is retried on a much tighter
  cadence than one three days out, and neither burns through its attempts early
  nor waits past its own deadline.

  ## The counter is executions, not `job.attempt`

  Recovery advances purely by snoozing, and from Oban 2.24 a snooze no longer
  advances `attempt`. The caller therefore passes
  `Tymeslot.Workers.SnoozePolicy.executions/1` — attempts and snoozes together
  — which is the number `attempt` used to carry. Bound against `attempt` alone
  this loop would never reach `@max_attempts`, leaving only the deadline to
  stop it and retrying a meeting booked far in advance far more than five
  times.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.{MeetingQueries, MeetingSchema, MeetingState}
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.Reminders
  alias Tymeslot.Workers.VideoRoom.Announcement
  alias Tymeslot.Workers.VideoRoom.ErrorPolicy

  require Logger

  # Attempts spent on ordinary retries before recovery takes over. The fallback
  # announcement (without a join link) goes out on exactly this attempt, once.
  @fallback_attempt 5

  # Recovery snoozes allowed after the fallback threshold.
  @max_attempts 5

  # Have the link written this long before the deadline, so a reminder rendering
  # at the same moment still picks it up.
  @cutoff_buffer_seconds 300

  # The meeting started before recovery produced a room: the booking went out
  # without a link, as designed, and there is nothing left to do.
  @meeting_started "Meeting already started"

  @typedoc "An Oban `perform/1` return value."
  @type decision :: {:snooze, pos_integer()} | {:discard, String.t()}

  @doc """
  Whether a discard reason from `decide/2` is an expected end of the job:
  the meeting started, was called off or went away before recovery finished.
  """
  @spec expected_discard?(term()) :: boolean()
  def expected_discard?(reason),
    do: reason == @meeting_started or ErrorPolicy.expected_discard?(reason)

  @doc """
  Whether this attempt has exhausted ordinary retries and entered recovery.

  `execution` counts attempts and snoozes alike; see the moduledoc.

  Recovery only applies to jobs that still owe the booking its announcement. A
  job created without `announce` has no deadline to race, so it simply retries
  and gives up on Oban's own schedule.
  """
  @spec recovering?(pos_integer(), boolean()) :: boolean()
  def recovering?(execution, announce), do: announce and execution >= @fallback_attempt

  @doc """
  Whether a job at this execution has already raised its fallback
  announcement, the one without a room: recovery does so on entry, at the
  fallback attempt, so any later execution follows it.

  It says the fallback was raised, not that it reached anyone. Only a
  reschedule reads it (`Announcement.deliver/3`), and a reschedule's fallback
  is raised once, its failure logged. A booking reads its announcement claim
  instead, which a failed fallback leaves free, and retries it on every
  recovery attempt until it goes out (`enter/4`).
  """
  @spec fallback_attempted?(pos_integer()) :: boolean()
  def fallback_attempted?(execution), do: execution > @fallback_attempt

  @doc """
  Enters recovery for a meeting and returns the resulting Oban decision.

  On the first recovery attempt this also raises the job's announcement
  without a join link, so the attendees are not left waiting on an email that
  may never come. `cause` is logged to distinguish a failing provider from a
  hanging one. An announcement that cannot be raised returns its error, so the
  job retries rather than snoozing past a booking nobody was told about.
  """
  @spec enter(String.t(), pos_integer(), String.t(), Announcement.t()) ::
          decision() | {:error, term()}
  def enter(meeting_id, execution, cause, announcement) do
    with :ok <- announce_on_entry(meeting_id, execution, cause, announcement) do
      decide(meeting_id, execution - @fallback_attempt + 1)
    end
  end

  defp announce_on_entry(meeting_id, @fallback_attempt = execution, cause, announcement) do
    Logger.warning("Video room creation entering recovery, announcing without a room",
      meeting_id: meeting_id,
      attempts: @fallback_attempt,
      cause: cause
    )

    send_fallback_notifications(meeting_id, announcement, execution)
  end

  # A booking whose fallback announcement failed is still owed one, and a
  # room that never arrives would otherwise leave it unannounced for good.
  # Each later attempt tries again; the booking's claim makes it a no-op once
  # an announcement has gone out.
  defp announce_on_entry(meeting_id, execution, _cause, :created = announcement),
    do: send_fallback_notifications(meeting_id, announcement, execution)

  defp announce_on_entry(_meeting_id, _execution, _cause, _announcement), do: :ok

  @doc """
  Raises the job's announcement without a video room link.

  Used both on entering recovery and when the failure is already known to be
  unrecoverable, so the attendees still receive their confirmation (or their
  reschedule notice) and anything subscribed to the event still learns of it.

  Recovery keeps retrying the room after this, and a late success is no reason
  to announce the meeting a second time; `Announcement.deliver/3` is what
  makes sure it does not, given `execution`.
  """
  @spec send_fallback_notifications(String.t(), Announcement.t(), pos_integer()) ::
          :ok | {:error, term()}
  def send_fallback_notifications(meeting_id, announcement, execution) do
    Logger.info("Announcing the meeting without a video room after creation failed",
      meeting_id: meeting_id
    )

    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        Announcement.deliver(announcement, meeting, fallback_attempted?(execution))

      {:error, _reason} ->
        Logger.error("Could not fetch meeting for fallback announcement",
          meeting_id: meeting_id
        )

        :ok
    end
  end

  @doc """
  The snooze before the next recovery attempt, spreading the remaining attempts
  evenly across the time left before the deadline.

  Returns `{:error, :deadline_passed}` once there is no longer enough time to be
  useful, which the caller turns into a discard.
  """
  @spec snooze_seconds(MeetingSchema.t(), pos_integer(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, :deadline_passed}
  def snooze_seconds(meeting, recovery_attempt, max_attempts \\ @max_attempts) do
    time_left =
      DateTime.diff(deadline(meeting), DateTime.utc_now()) - @cutoff_buffer_seconds

    if time_left <= 0 do
      {:error, :deadline_passed}
    else
      remaining_attempts = max(max_attempts - recovery_attempt + 1, 1)
      {:ok, max(div(time_left, remaining_attempts), 1)}
    end
  end

  @doc """
  The moment by which the join link must exist: the earliest reminder that will
  fire, or the meeting start when there are no reminders.
  """
  @spec deadline(MeetingSchema.t()) :: DateTime.t()
  def deadline(meeting) do
    case reminders(meeting) do
      [] -> meeting.start_time
      list -> DateTime.add(meeting.start_time, -earliest_offset(list, meeting), :second)
    end
  end

  defp decide(_meeting_id, recovery_attempt) when recovery_attempt > @max_attempts,
    do: {:discard, "Recovery attempts exhausted"}

  defp decide(meeting_id, recovery_attempt) do
    with {:ok, meeting} <- MeetingQueries.get_meeting(meeting_id),
         false <- MeetingState.released_status?(meeting.status),
         :gt <- DateTime.compare(meeting.start_time, DateTime.utc_now()),
         {:ok, seconds} <- snooze_seconds(meeting, recovery_attempt) do
      {:snooze, seconds}
    else
      {:error, :not_found} -> {:discard, ErrorPolicy.discard_reason(:meeting_not_found)}
      {:error, :deadline_passed} -> {:discard, "Recovery deadline passed"}
      true -> {:discard, ErrorPolicy.discard_reason(:meeting_released)}
      _started -> {:discard, @meeting_started}
    end
  end

  # A meeting's own reminders win; otherwise fall back to its type's configured
  # ones. Either may legitimately be absent, leaving the meeting start as the
  # only deadline.
  defp reminders(%{reminders: list}) when is_list(list) and list != [], do: list

  defp reminders(%{meeting_type_id: nil}), do: []

  defp reminders(meeting) do
    case MeetingTypeQueries.get_meeting_type_t(meeting.meeting_type_id, meeting.organizer_user_id) do
      {:ok, %{reminder_config: config}} when is_list(config) and config != [] -> config
      _none -> []
    end
  end

  # The earliest reminder is the one furthest ahead of the meeting, so the
  # largest offset wins. A reminder stored in a shape this cannot read is worth
  # a warning but not a crashed job, so it counts as zero and the others decide.
  defp earliest_offset(reminders, meeting) do
    reminders
    |> Enum.map(&offset_seconds(&1, meeting))
    |> Enum.max()
  end

  defp offset_seconds(reminder, meeting) do
    value = Map.get(reminder, :value) || Map.get(reminder, "value")
    unit = Map.get(reminder, :unit) || Map.get(reminder, "unit")

    try do
      Reminders.reminder_interval_seconds(value, unit)
    rescue
      exception ->
        Logger.warning("Ignoring unreadable reminder interval",
          meeting_id: meeting.id,
          value: LogFormat.reason(value),
          unit: LogFormat.reason(unit),
          error: Exception.message(exception)
        )

        0
    end
  end
end
