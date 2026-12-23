defmodule Tymeslot.Meetings.AttendeeNotifications.Worker do
  @moduledoc """
  Runs at the end of the 2-minute debounce window. Re-reads the current event
  state, re-diffs it against `last_notified_state`, and either dispatches a
  single batched notification email reflecting the aggregated delta or no-ops
  if the effective diff is empty.

  `ChangeNotice` works the notice out, sends it and records what the guests
  were told. That whole read/dispatch/persist path runs inside a
  `Repo.transaction/1` so a failing step rolls back and the next Oban retry
  sees the same starting state.

  ## Changes saved to sync later

  An edit made while a CalDAV server could not be reached is saved on the
  cached row and replayed on a later sync. Until that replay succeeds the
  job does not run: it snoozes (`ReplayWait`), so the attendees hear about
  the change once the calendar holds it, and hear about it once, diffed
  against the baseline as usual, however many edits were saved meanwhile.

  ## Rows about to go

  A move to another calendar and a write to a whole series delete cached rows
  whose job may still be waiting. `Dispatcher.send_pending/2` does the job's
  work before they go.

  ## Deletes

  Only updates come through here. A deleted event has no row left to re-read,
  so its cancellation is sent at once from the cached row as the delete
  succeeds (`AttendeeNotifications.event_deleted_confirm/3`). A `"delete"` job
  enqueued before that carries nothing but the event's id: its row is gone
  once the delete succeeded, and still there only when the delete did not
  happen, so either way there is nothing it may send, and it completes
  without sending.
  """

  use Oban.Worker, queue: :emails, max_attempts: 5

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeNotice
  alias Tymeslot.Meetings.AttendeeNotifications.ReplayWait
  alias Tymeslot.Repo

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"action" => "delete"} = args}) do
    Logger.info("AttendeeNotifications.Worker skipped a legacy delete job",
      event_id: args["event_id"],
      kind: args["kind"],
      action: "delete"
    )

    :ok
  end

  def perform(%Oban.Job{args: %{"event_id" => id, "kind" => kind, "action" => action}} = job) do
    # A missing event is left to `do_run/3`, which reports it.
    event =
      case load_event(id, kind) do
        {:ok, event} -> event
        {:error, :not_found} -> nil
      end

    if event && ReplayWait.awaiting_replay?(event) do
      ReplayWait.wait(job)
    else
      notes = event && ChangeNotice.read_notes(event)
      txn_result = Repo.transaction(fn -> do_run(id, kind, notes) end)
      handle_result(txn_result, id, kind, action)
    end
  end

  defp do_run(id, kind, notes) do
    with {:ok, event} <- load_event(id, kind),
         :ok <- ChangeNotice.send(event, notes, :cached_row) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp handle_result({:ok, _result}, _id, _kind, _action), do: :ok

  defp handle_result({:error, :not_found}, id, kind, action) do
    Logger.info("AttendeeNotifications.Worker skipped — event not found",
      event_id: id,
      kind: kind,
      action: action
    )

    :ok
  end

  defp handle_result({:error, reason}, id, kind, action) do
    Logger.error("AttendeeNotifications.Worker failed",
      event_id: id,
      kind: kind,
      action: action,
      reason: LogFormat.reason(reason)
    )

    {:error, reason}
  end

  defp load_event(id, "provider_calendar_event") when is_integer(id),
    do: fetch_provider_event(id)

  defp load_event(id, "provider_calendar_event") when is_binary(id) do
    case Integer.parse(id) do
      {int_id, ""} -> fetch_provider_event(int_id)
      _other -> {:error, :not_found}
    end
  end

  defp load_event(_id, _kind), do: {:error, :not_found}

  # Preload :calendar_integration so `ChangeNotice` can resolve the owning
  # user: the enqueued EmailWorker job needs a concrete user_id to look up
  # the organiser's address in IntegrationEmails.
  defp fetch_provider_event(id) do
    with {:ok, event} <- ProviderCalendarEventQueries.fetch(id) do
      {:ok, Repo.preload(event, :calendar_integration)}
    end
  end
end
