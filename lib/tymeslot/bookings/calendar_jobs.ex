defmodule Tymeslot.Bookings.CalendarJobs do
  @moduledoc """
  Shared calendar event job scheduling for bookings.

  This module provides a single interface for scheduling calendar event worker jobs
  for both meeting creation and rescheduling operations, reducing duplication and
  ensuring consistent handling across the codebase.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Meetings.MeetingCalendarQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Workers.CalendarEventWorker

  @typedoc "Any map or struct that exposes a UUID `:id` field."
  @type identifiable :: %{required(:id) => String.t(), optional(atom()) => term()}

  @doc """
  Schedules a calendar event job for a meeting.

  Handles both creation and update actions with appropriate priority levels.
  Treats duplicate job scheduling (unique constraint) as a non-error success case.

  A `"create"` is a booking coming to life, its video job set off beside it,
  so the moment is recorded on the meeting (`provisioning_started_at`): the
  two jobs time their wait for each other from it
  (`Tymeslot.Integrations.MeetingProvisioning`). It is recorded before the
  job is inserted, so that no job can run without it.

  ## Parameters
  - meeting: The meeting struct containing the ID
  - action: The action to perform, either "create" or "update"

  ## Returns
  - {:ok, :scheduled} if the job was successfully created
  - {:ok, :already_scheduled} if a job with the same parameters already exists
  - {:error, changeset} if job insertion fails for other reasons
  """
  @spec schedule_job(identifiable(), String.t()) :: {:ok, atom()} | {:error, any()}
  def schedule_job(meeting, action) when is_binary(action) do
    if action == "create",
      do: MeetingCalendarQueries.put_provisioning_started(meeting.id, Clock.utc_now())

    priority = priority_for_action(action)

    job_changeset =
      CalendarEventWorker.new(
        %{"action" => action, "meeting_id" => meeting.id},
        queue: :calendar_events,
        priority: priority,
        unique: [
          period: CalendarEventScheduler.unique_period(),
          fields: [:args, :queue],
          keys: [:action, :meeting_id],
          states: CalendarEventScheduler.unique_states(action)
        ]
      )

    case Oban.insert(job_changeset) do
      {:ok, %{conflict?: true}} -> {:ok, :already_scheduled}
      {:ok, _job} -> {:ok, :scheduled}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Schedules the update of the calendar event of `meeting`, just given a new
  time, in the transaction that wrote it.

  The host may have deleted that event while its server was down, which cancels
  the booking once the delete goes through. The booking stands at its new time
  instead (`QueueWiring.withdraw_cancellation/1`).
  """
  @spec schedule_move(MeetingSchema.t()) :: {:ok, atom()} | {:error, any()}
  def schedule_move(meeting) do
    :ok = QueueWiring.withdraw_cancellation(meeting)
    schedule_job(meeting, "update")
  end

  @doc """
  Returns the appropriate Oban job priority for the given action.

  - "create" actions have priority 0 (higher priority)
  - "update" actions have priority 2 (lower priority)
  """
  @spec priority_for_action(String.t()) :: integer()
  def priority_for_action("create"), do: 0
  def priority_for_action("update"), do: 2
  def priority_for_action(_action), do: 1
end
