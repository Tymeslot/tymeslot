defmodule Tymeslot.Workers.SyncIcsCalendarWorker do
  @moduledoc """
  Oban worker that refreshes a subscribed calendar feed into the local event
  cache (`Tymeslot.Integrations.Calendar.Ics.SyncCycle`) and turns the
  outcome into the job's verdict.

  A 401 or 403 means the feed URL has been revoked or rotated, which no
  amount of retrying will fix: the integration is flagged `needs_reauth` and
  the job discarded so the user is prompted to paste a fresh link. A feed
  address the SSRF guard refuses is just as final, and so is a feed that is too
  large, or whose run was stopped for taking too long, which would only be
  downloaded again to be refused again: the error is recorded and the job
  discarded, and the cached events keep blocking. Everything else records a sync error and
  retries.

  A publisher that is unreachable or failing through every attempt ends in a
  discard rather than a failure, so its outage does not raise an admin alert;
  see `give_up_or_retry/2`.

  A feed holding events that could not be read is a completed cycle with a
  notice for its owner (`Tymeslot.Integrations.Calendar.UnreadEvents`).

  A feed whose turn to be parsed did not come (`:busy`, this node's own load)
  is snoozed: neither the publisher nor the owner is at fault, so nothing is
  recorded against the integration unless the wait runs out.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 5,
    # After every write of a booking, and after a requested sync
    # (`Tymeslot.Workers.SyncRequest`).
    priority: 4,
    unique: [
      # Longer than the whole retry ladder (`backoff/1`) with every fetch
      # timing out, and the snoozes of a busy node besides, so the next sweep
      # folds into a refresh still retrying.
      period: 1800,
      keys: [:calendar_integration_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  require Logger

  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Ics.Feed
  alias Tymeslot.Integrations.Calendar.Ics.SyncCycle
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.CalendarSyncJob
  alias Tymeslot.Workers.ReauthOutcome
  alias Tymeslot.Workers.SyncRequest

  @doc """
  Enqueues a feed refresh for the subscription `integration_id`. A refresh
  already waiting runs in its place; one already running runs again once it
  finishes, since it may have fetched the feed before the request (see
  `Tymeslot.Workers.SyncRequest`).
  """
  @spec enqueue(pos_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(integration_id),
    do: SyncRequest.insert(__MODULE__, %{"calendar_integration_id" => integration_id})

  @behaviour ExpectedJobOutcome

  # The integration is gone, or only its owner can fix it: by reconnecting,
  # or by replacing a feed that is too large or whose URL points at a private
  # or local address.
  # An outage at the publisher is retried by the next sweep. A subscription
  # without a feed URL is recorded.
  @integration_gone "Integration not found"
  @blocked_url "Subscription URL blocked by SSRF protection"
  @too_large "Calendar feed holds more than Tymeslot can process at once"
  @took_too_long "Reading the calendar feed took longer than it may"
  @transient "Calendar feed unavailable; the next scheduled sweep will retry"

  @busy_snooze_seconds 60
  # With the half minute each run waits for its turn, about ten minutes.
  @max_busy_snoozes 8

  # The statuses below 500 that also mean "try again later".
  @retry_later_statuses [408, 425, 429]

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason in [@integration_gone, @blocked_url, @too_large, @took_too_long, @transient] or
        reason == ReauthHandling.discard_reason()

  @impl Oban.Worker
  # 30s, 90s, 240s, 480s: 14 minutes of waiting in all, long enough to ride
  # out a short outage at the publisher and about one round of
  # `FallbackSyncSweepWorker` (every 15 minutes).
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, [30, 90, 240, 480])

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    CalendarSyncJob.run(job, &sync(&1, job),
      max_snoozes: @max_busy_snoozes,
      exhausted_reason: "Too busy with other large calendars to read this feed"
    )
  end

  defp sync(integration, job) do
    # A requested refresh (`enqueue/1`) reads the feed in full: its owner asks
    # because something looks missing.
    case SyncCycle.run(integration, full: is_map_key(job.args, "requested_at")) do
      :ok ->
        UnreadEvents.verdict(integration)

      {:error, :unauthorised} ->
        ReauthOutcome.handle_reauth_required(integration, cause: :rejected_subscription_url)

      {:error, :missing_url} ->
        Logger.error("Calendar subscription has no feed URL stored",
          calendar_integration_id: integration.id
        )

        {:discard, "Subscription has no feed URL"}

      # Already logged where it was refused: an address by the HTTP client, a
      # redirect to a refused port by `SsrfGuard.validate_port/2`.
      {:error, {:blocked, _reason} = blocked} ->
        CalendarIntegrationQueries.mark_sync_error(integration, Feed.sync_error_message(blocked))
        {:discard, @blocked_url}

      {:error, :busy} ->
        {:snooze, @busy_snooze_seconds}

      {:error, :too_large} ->
        record_failure(integration, :too_large)
        {:discard, @too_large}

      {:error, :took_too_long} ->
        record_failure(integration, :took_too_long)
        {:discard, @took_too_long}

      {:error, reason} ->
        record_failure(integration, reason)
        give_up_or_retry(reason, job)
    end
  end

  # An operator cannot fix someone else's server. The next sweep tries again,
  # and the failure streak surfaces a feed that never comes back to its owner.
  # Every other failure (a feed that does not parse, a failed cache write)
  # stays an error on the last attempt, and is recorded.
  defp give_up_or_retry(reason, %Oban.Job{attempt: attempt, max_attempts: max_attempts})
       when attempt >= max_attempts do
    if publisher_unavailable?(reason), do: {:discard, @transient}, else: {:error, reason}
  end

  defp give_up_or_retry(reason, _job), do: {:error, reason}

  defp publisher_unavailable?({:transport, _reason}), do: true

  defp publisher_unavailable?({:http_status, status}),
    do: status >= 500 or status in @retry_later_statuses

  defp publisher_unavailable?(_reason), do: false

  # The failure streak is not recorded here: `perform/1` feeds the whole
  # cycle's verdict to `SyncHealth.record_outcome/2`, and the revoked-URL and
  # missing-URL clauses never reach this helper. This one owns the message the
  # dashboard shows.
  defp record_failure(integration, reason) do
    Logger.error("Calendar subscription sync failed",
      calendar_integration_id: integration.id,
      error: LogFormat.reason(reason)
    )

    CalendarIntegrationQueries.mark_sync_error(integration, Feed.sync_error_message(reason))
  end
end
