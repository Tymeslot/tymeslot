defmodule Tymeslot.Workers.CheckOutlookBookingWorker do
  @moduledoc """
  Oban worker that looks for the Outlook event of a booking after it was
  reported gone, and cancels the booking or follows the event
  (`Tymeslot.Integrations.Calendar.Outlook.MissingBookings`).

  A lookup Graph does not answer is made again, at growing intervals, by
  snoozing: it says nothing about the integration's sync, so it is neither a
  failed job nor recorded against the integration's health. Once the check is
  `@give_up_after_hours` old the next failed lookup is its last, and the
  booking stands, its host told that the event is gone.

  A check queued before the integration was connected to another account is
  discarded: that account not having the event says nothing about it.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:calendar_integration_id, :event_id, :cause, :calendar_id, :account_id],
      # A check already running may have looked before this report.
      states: [:available, :scheduled, :retryable]
    ]

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.MissingBookings
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.CalendarSyncJob
  alias Tymeslot.Workers.SnoozePolicy

  @behaviour ExpectedJobOutcome

  @integration_gone "Integration not found"

  # A move is reported as it happens, and a booking cancelled because the
  # event was not in its new calendar yet could not be taken back.
  @settle_seconds 60

  @give_up_after_hours 72
  @retry_seconds [120, 300, 900, 1800, 3600]

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do: reason in [@integration_gone, CalendarSyncJob.account_changed()]

  # A check that knows the event's UID settles what one without it can only
  # report, so one without stands back for any other of the same event.
  @unique_without_uid [
    period: :infinity,
    keys: [:calendar_integration_id, :event_id, :account_id],
    states: [:available, :scheduled, :executing, :retryable]
  ]

  @doc """
  Queues a check of the event `missing` names, unless one is waiting to run.
  Without a UID, any check of the event still to finish is enough.
  """
  @spec enqueue(CalendarIntegrationSchema.t(), MissingBookings.missing()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(integration, %{event_id: event_id, uid: uid, cause: cause}) do
    {cause, calendar_id} = dump_cause(cause)

    %{
      "calendar_integration_id" => integration.id,
      "account_id" => integration.provider_account_id,
      "event_id" => event_id,
      "uid" => uid,
      "cause" => cause,
      "calendar_id" => calendar_id
    }
    |> new([schedule_in: @settle_seconds] ++ unique(uid))
    |> Oban.insert()
  end

  defp unique(nil), do: [unique: @unique_without_uid]
  defp unique(_uid), do: []

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"calendar_integration_id" => integration_id} = args} = job) do
    missing = %{event_id: args["event_id"], uid: args["uid"], cause: load_cause(args)}

    case CalendarIntegrationQueries.get(integration_id) do
      {:ok, integration} ->
        if CalendarSyncJob.other_account?(args, integration),
          do: {:discard, CalendarSyncJob.account_changed()},
          else:
            integration |> MissingBookings.check(missing, last?: overdue?(job)) |> verdict(job)

      {:error, :not_found} ->
        {:discard, @integration_gone}

      # Its owner has been asked to reconnect it.
      {:error, :requires_reencryption, _integration} ->
        if overdue?(job), do: :ok, else: snooze(job)
    end
  end

  defp verdict({:unanswered, _reason}, job), do: snooze(job)
  defp verdict(result, _job), do: result

  defp snooze(job),
    do: {:snooze, job |> SnoozePolicy.executions() |> Backoff.ladder(@retry_seconds)}

  defp overdue?(%Oban.Job{inserted_at: inserted_at}),
    do: DateTime.diff(Clock.utc_now(), inserted_at, :hour) >= @give_up_after_hours

  defp dump_cause({:calendar, calendar_id}), do: {"calendar", calendar_id}
  defp dump_cause(cause), do: {Atom.to_string(cause), nil}

  defp load_cause(%{"cause" => "calendar", "calendar_id" => calendar_id}),
    do: {:calendar, calendar_id}

  defp load_cause(%{"cause" => "default"}), do: :default
  defp load_cause(%{"cause" => "notification"}), do: :notification
  defp load_cause(%{"cause" => "replaced"}), do: :replaced
end
