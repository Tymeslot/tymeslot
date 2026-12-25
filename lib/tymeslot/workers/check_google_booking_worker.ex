defmodule Tymeslot.Workers.CheckGoogleBookingWorker do
  @moduledoc """
  Oban worker that looks for the Google event of a booking after it was found
  missing, and cancels the booking or follows the event
  (`Tymeslot.Integrations.Calendar.Google.MissingBookings`).

  A lookup Google does not answer is made again, at growing intervals, by
  snoozing: it says nothing about the integration's sync, so it is neither a
  failed job nor recorded against the integration's health. Once the check is
  `@give_up_after_hours` old the next failed lookup is its last, and the
  booking stands, its host told that the event is gone.

  Only an event known to have stood is taken for deleted
  (`CalendarEventMapping.seen?/1`); of any other the host is told instead.

  A booking given another event or calendar since it was queued is left alone:
  what was missing is no longer its event.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:calendar_integration_id, :meeting_id, :event_id, :calendar_id],
      # A check already running may have looked before this report.
      states: [:available, :scheduled, :retryable]
    ]

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google.MissingBookings
  alias Tymeslot.Jobs
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.SnoozePolicy

  @behaviour ExpectedJobOutcome

  @integration_gone "Integration not found"

  # Tymeslot may be writing the event anew as it is found missing, and a
  # cancellation could not be taken back.
  @settle_seconds 60

  @give_up_after_hours 72
  @retry_seconds [120, 300, 900, 1800, 3600]

  # A sync finds the event missing on every run, and a check that Google
  # refused would find no more a moment later. Once the host has been told, what
  # is left to find is that the account can see the event's calendar again. That
  # an event is back where it was, the sync finds by itself.
  @recent_seconds 3600
  @recent_once_told_seconds 86_400

  @impl ExpectedJobOutcome
  def expected_outcome?(reason), do: reason == @integration_gone

  @doc "Queues a check of the event `meeting` names, unless one is waiting to run."
  @spec enqueue(pos_integer(), MeetingSchema.t()) :: :ok | {:error, term()}
  def enqueue(integration_id, meeting) do
    changeset = integration_id |> args(meeting) |> new(schedule_in: @settle_seconds)
    with {:ok, _job} <- Oban.insert(changeset), do: :ok
  end

  @doc """
  As `enqueue/2`, but not while a check has yet to end, whatever its age, nor
  within an hour of one that has, or a day once the host has been told that
  the event is missing (`CalendarEventMapping.missing_told?/1`): a second would
  only start the `@give_up_after_hours` anew.
  """
  @spec enqueue_unless_recent(pos_integer(), MeetingSchema.t()) :: :ok | {:error, term()}
  def enqueue_unless_recent(integration_id, meeting) do
    since = DateTime.add(Clock.utc_now(), -recent_seconds(meeting), :second)

    if Jobs.job_since?(__MODULE__, args(integration_id, meeting), since),
      do: :ok,
      else: enqueue(integration_id, meeting)
  end

  defp recent_seconds(meeting) do
    if CalendarEventMapping.missing_told?(meeting),
      do: @recent_once_told_seconds,
      else: @recent_seconds
  end

  defp args(integration_id, meeting) do
    %{
      "calendar_integration_id" => integration_id,
      "meeting_id" => meeting.id,
      "event_id" => meeting.provider_event_id,
      "calendar_id" => MissingBookings.calendar_of(meeting)
    }
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"calendar_integration_id" => integration_id} = args} = job) do
    case CalendarIntegrationQueries.get(integration_id) do
      {:ok, integration} ->
        check(integration, args, job)

      {:error, :not_found} ->
        {:discard, @integration_gone}

      # Its owner has been asked to reconnect it.
      {:error, :requires_reencryption, _integration} ->
        if overdue?(job), do: :ok, else: snooze(job)
    end
  end

  defp check(integration, args, job) do
    with {:ok, meeting} <- MeetingQueries.get_meeting(args["meeting_id"]),
         true <- still_names?(meeting, args),
         {:unanswered, _reason} <-
           MissingBookings.check(integration, meeting, last?: overdue?(job)) do
      snooze(job)
    else
      _settled_or_moved_on -> :ok
    end
  end

  defp still_names?(meeting, args) do
    meeting.calendar_integration_id == args["calendar_integration_id"] and
      meeting.provider_event_id == args["event_id"] and
      MissingBookings.calendar_of(meeting) == args["calendar_id"]
  end

  defp snooze(job),
    do: {:snooze, job |> SnoozePolicy.executions() |> Backoff.ladder(@retry_seconds)}

  defp overdue?(%Oban.Job{inserted_at: inserted_at}),
    do: DateTime.diff(Clock.utc_now(), inserted_at, :hour) >= @give_up_after_hours
end
