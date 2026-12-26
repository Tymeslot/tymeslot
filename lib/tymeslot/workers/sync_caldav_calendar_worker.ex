defmodule Tymeslot.Workers.SyncCalDavCalendarWorker do
  @moduledoc """
  Oban worker that syncs a CalDAV calendar integration.

  The protocol work lives in `Tymeslot.Integrations.Calendar.CalDAV.Sync`,
  which reports outcomes without deciding what they mean. This module supplies
  that decision: which failures are worth another attempt, which are permanent
  until someone reconnects, and which need the integration flagged in the
  dashboard first.

  ## Per-integration deduplication

  `unique: [period: 300, keys: [:calendar_integration_id]]` prevents duplicate
  jobs from accumulating when a sweep worker or external trigger enqueues a job
  for an integration that already has one queued or running. A requested full
  fetch (`enqueue_full_fetch/1`) is the exception that is not absorbed: it
  upgrades a waiting job, or makes a running one run again, see
  `Tymeslot.Workers.SyncRequest`.

  ## Missing bookings

  A booking whose event has gone missing is cancelled only once the event has
  stayed missing for a while (`CalDAV.MissingBookings`). So that a real
  deletion does not wait for the next poll, a job whose first run leaves such
  a check outstanding snoozes and runs once more, with the same args. What that
  run leaves open is left to the poll.

  A calendar that was refused, or whose busy times could not be read, does not
  stand in the way: the repeat meets it again and reports it. Any other failure
  is reported at once, and the check left to the poll.

  ## Unread events

  A sync that met events it could not read is a completed cycle with a notice
  for the owner (`Tymeslot.Integrations.Calendar.UnreadEvents`), unless a
  refused calendar, below, needs the notice.

  ## Auth errors (REQ-012)

  A 401 or 403 always discards the cycle, and flags the integration's
  `needs_reauth` field only once the rejection has lasted a few cycles
  (`Tymeslot.Workers.PasswordRejection`).

  A 403 for one calendar while the server lets others be read is not about the
  credentials. The rest go on syncing, so it is recorded as a completed cycle
  with a notice naming the calendar (`{:completed, notice}`,
  `Tymeslot.Workers.SyncHealth`), as another person's mailbox that refuses an
  Exchange login is: a share withdrawn for good is not a failing connection,
  to be reported unhealthy and in the end paused.

  When bookings are written to that calendar, by default or because a meeting
  type names it, the owner is asked to choose another, under the same count of
  cycles, since bookings cannot be written to it and none is chosen in its
  place. Such a cycle never counts as completed, so nothing clears the flag
  while the refusal lasts.

  Once flagged, the owner has to reconnect. If writing the flag fails the
  worker returns `{:error, …}` so Oban retries and takes another shot at
  recording it. The `is_active` flag is left unchanged so the integration
  stays visible in the dashboard.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 3,
    # After every write of a booking, and after a requested sync
    # (`Tymeslot.Workers.SyncRequest`).
    priority: 4,
    unique: [
      period: 300,
      keys: [:calendar_integration_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  use Gettext, backend: TymeslotWeb.Gettext

  import Tymeslot.Workers.PasswordRejection.Reasons, only: [is_rejection: 1]

  require Logger

  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Integrations.Calendar.CalDAV.Errors, as: CalDAVErrors
  alias Tymeslot.Integrations.Calendar.CalDAV.MissingBookings
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.MeetingTypes.BookingCalendar
  alias Tymeslot.Workers.CalendarSyncJob
  alias Tymeslot.Workers.PasswordRejection
  alias Tymeslot.Workers.ReauthOutcome
  alias Tymeslot.Workers.SnoozePolicy
  alias Tymeslot.Workers.SyncRequest

  # Without one Oban lets a job run for ever. A sync is the offline queue's
  # bounded replay (see `CalDAV.OfflineQueue`) followed by the pull; this is
  # far above what either needs, and only ends a job that is truly stuck.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @doc """
  Enqueues a full fetch of the CalDAV integration `integration_id`, the sync
  the dashboard's Refresh asks for: every calendar is read in full rather
  than by delta, so a change the delta would not report (or a cached row
  removed on purpose) comes back. A sync already waiting for the
  integration runs in its place, as a full fetch; one already running runs
  again as a full fetch once it finishes, since it may have read the server
  before the request (see `Tymeslot.Workers.SyncRequest`).
  """
  @spec enqueue_full_fetch(pos_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_full_fetch(integration_id) do
    SyncRequest.insert(__MODULE__, %{
      "calendar_integration_id" => integration_id,
      "force_full_fetch" => true
    })
  end

  @behaviour ExpectedJobOutcome

  # The integration is gone, or only its owner can fix it by reconnecting.
  # A server error or a server that never answered is retried by the next
  # sync, as is a listing the deletion circuit breaker refused, and a refusal
  # (`@server_refused`) is the owner's server configuration.
  @integration_gone "Integration not found"

  @credentials_rejected "CalDAV server rejected credentials — reauthentication required"
  @credentials_rejected_unconfirmed "CalDAV server rejected credentials; retrying next sync before reauth"
  @calendar_gone "CalDAV booking calendar not found — user action required"
  @booking_calendar_refused "CalDAV server refuses access to the booking calendar: user action required"
  @booking_calendar_refused_unconfirmed "CalDAV server refused access to the booking calendar; retrying next sync before reauth"
  @no_calendar "CalDAV integration has no calendar selected — user action required"
  @server_error "CalDAV server returned a server error; the next scheduled sync will retry"
  @server_unreachable "CalDAV server did not respond; the next scheduled sync will retry"
  @too_large "CalDAV server returned more data than Tymeslot can process at once"
  @unreadable_data "CalDAV server listed events without readable calendar data; the cached events are kept and the next scheduled sync will retry"
  @free_busy_unreadable "A CalDAV calendar shared as busy times only could not be read; its last busy times are kept and the next scheduled sync will retry"
  @bulk_deletion_refused "CalDAV deletion circuit breaker refused a suspicious bulk deletion"
  @server_refused "CalDAV server refused the sync request"

  # An open breaker is waited out with a snooze, which from Oban 2.24 costs no
  # attempt; without a bound a host whose breaker never closes would keep the
  # job snoozing for ever, with no alert.
  @max_circuit_open_snoozes 12

  # Kept past the settling time, so that the repeat is sure to find it over.
  @booking_check_margin_seconds 30

  @busy_snooze_seconds 60

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason in [
        @integration_gone,
        @credentials_rejected,
        @credentials_rejected_unconfirmed,
        @calendar_gone,
        @booking_calendar_refused,
        @booking_calendar_refused_unconfirmed,
        @no_calendar,
        @server_error,
        @server_unreachable,
        @too_large,
        @unreadable_data,
        @free_busy_unreadable,
        @bulk_deletion_refused
      ] or reason == ReauthHandling.discard_reason() or refusal?(reason)

  defp refusal?(reason) when is_binary(reason),
    do: String.starts_with?(reason, @server_refused <> ": ")

  defp refusal?(_reason), do: false

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    force_full_fetch? = Map.get(args, "force_full_fetch", false) == true

    CalendarSyncJob.run(job, &sync(&1, job, force_full_fetch?),
      max_snoozes: @max_circuit_open_snoozes,
      exhausted_reason:
        "CalDAV server's circuit breaker did not close, or this node stayed too busy, within the maximum wait"
    )
  end

  defp sync(integration, job, force_full_fetch?) do
    {result, reads} = Sync.run(integration, force_full_fetch?)

    # A blocking calendar the server refuses closes the booking page, which
    # its host is emailed about, whatever else came of the sync.
    ReadRefusal.settle(integration, reads)

    result
    |> tap(&record_failure(integration, &1))
    |> tap(&PasswordRejection.break_streak(integration, &1))
    |> check_bookings_again(reads, job)
    |> handle_sync_result(integration)
  end

  # One early repeat per job: a check still outstanding after it is waiting for
  # a server that does not answer, or for its turn among many.
  defp check_bookings_again({:error, reason} = result, %{checks_outstanding?: true}, job) do
    if repeatable?(reason) and SnoozePolicy.executions(job) == 1,
      do: {:snooze, MissingBookings.settle_seconds() + @booking_check_margin_seconds},
      else: result
  end

  defp check_bookings_again(result, _reads, _job), do: result

  # The results of a sync that applied the events of every calendar it was let
  # read, so that a repeat has only the check, and the same report, to add.
  defp repeatable?(reason)
       when reason in [:booking_checks_outstanding, :booking_calendar_refused],
       do: true

  defp repeatable?({kind, _detail})
       when kind in [:calendar_refused, :meeting_type_calendar_refused, :free_busy_unreadable],
       do: true

  defp repeatable?(_reason), do: false

  # Every clause below that discards is a failure no operator or user would
  # otherwise hear about, which is why the verdict they produce is fed to
  # `SyncHealth.record_outcome/2` above rather than dropped; see that module
  # for why both halves belong at the job boundary. The streak is not cleared
  # in `CalDAV.Sync.State.put/2`, which runs once per calendar path and per
  # tier step: a healthy first calendar would wipe the streak a failing second
  # calendar was accumulating, and the badge would stay green through an
  # indefinite outage.
  defp handle_sync_result(:ok, integration), do: UnreadEvents.verdict(integration)
  defp handle_sync_result({:snooze, _seconds} = snooze, _integration), do: snooze

  # The server was read and everything it returned is cached; only whether a
  # missing booking was deleted or moved is still open, and the sync token
  # held back makes the next cycle ask again. The connection works, so this is
  # no failure to count towards the unhealthy badge and the pause behind it.
  defp handle_sync_result({:error, :booking_checks_outstanding}, integration),
    do: UnreadEvents.verdict(integration)

  # The server rejected the stored credentials. The streak of rejected cycles
  # decides whether the rejection is believed yet.
  defp handle_sync_result({:error, reason}, integration) when is_rejection(reason) do
    PasswordRejection.settle(integration,
      message: rejected_credentials_reason(integration.provider),
      confirmed: @credentials_rejected,
      unconfirmed: @credentials_rejected_unconfirmed
    )
  end

  # The calendar bookings are written to is gone. Nothing can be synced into it
  # until the owner picks a different one.
  defp handle_sync_result({:error, :booking_calendar_missing}, integration) do
    Logger.warning(
      "CalDAV booking calendar no longer exists; flagging integration for reconnection",
      calendar_integration_id: integration.id
    )

    ReauthOutcome.flag_for_reconnection(
      integration,
      dgettext_noop(
        "integrations_calendar",
        "The booking calendar no longer exists on the CalDAV server. Please reconnect the integration and select a different calendar."
      ),
      @calendar_gone,
      :calendar_gone
    )
  end

  # The server reads other calendars with these credentials but refuses the one
  # bookings are written to. Its owner has to choose another: bookings are
  # never moved to a calendar nobody picked for them.
  defp handle_sync_result({:error, :booking_calendar_refused}, integration) do
    PasswordRejection.settle(integration,
      message:
        dgettext_noop(
          "integrations_calendar",
          "The CalDAV server refuses access to the booking calendar. Please reconnect the integration and select a different calendar."
        ),
      confirmed: @booking_calendar_refused,
      unconfirmed: @booking_calendar_refused_unconfirmed,
      cause: :calendar_refused
    )
  end

  # The same, for a calendar only meeting types book into. With none left by
  # now, it is refused like any other calendar.
  defp handle_sync_result({:error, {:meeting_type_calendar_refused, path}}, integration) do
    case BookingCalendar.meeting_types_booking_into(integration, path) do
      [] ->
        handle_sync_result({:error, {:calendar_refused, path}}, integration)

      meeting_types ->
        reason =
          {:meeting_type_calendar_refused, ReadRefusal.calendar_name(integration, path),
           meeting_types}

        PasswordRejection.settle(integration,
          message: CalDAVErrors.describe_error(reason),
          confirmed: @booking_calendar_refused,
          unconfirmed: @booking_calendar_refused_unconfirmed,
          cause: :calendar_refused
        )
    end
  end

  # Another calendar's share was withdrawn or narrowed. Every calendar the
  # server lets this account read was synced, so the cycle is complete but
  # for the notice.
  defp handle_sync_result({:error, {:calendar_refused, path}}, integration) do
    Logger.warning("CalDAV server refused access to one calendar",
      calendar_integration_id: integration.id,
      calendar_path: path
    )

    refused =
      if ReadRefusal.blocks?(integration, path),
        do: :blocking_calendar_refused,
        else: :calendar_refused

    {:completed,
     CalDAVErrors.describe_error({refused, ReadRefusal.calendar_name(integration, path)})}
  end

  # No calendar is selected, so there is nothing to sync into. Returning :ok
  # would report a successful sync of nothing: the failure streak would reset
  # every cycle, no badge or notification would fire, and the fallback sweep
  # would re-enqueue the same no-op indefinitely because the timestamps it
  # keys off never advance. Flagging the integration stops the loop, since the
  # sweep's population excludes integrations awaiting reconnection.
  defp handle_sync_result({:error, :no_calendar_paths}, integration) do
    Logger.warning(
      "CalDAV integration has no calendar selected; flagging integration for reconnection",
      calendar_integration_id: integration.id
    )

    ReauthOutcome.flag_for_reconnection(
      integration,
      dgettext_noop(
        "integrations_calendar",
        "No calendar is selected for this integration, so nothing can be synced. Please reconnect the integration and select a calendar."
      ),
      @no_calendar,
      :no_calendar
    )
  end

  # The deletion circuit breaker refuses a listing, not an attempt: a retry
  # within the same cycle re-fetches the same data and refuses identically, so
  # retrying costs three times the work for a guaranteed identical outcome and
  # raises a permanent-failure admin alert every cycle. Discard instead — the
  # refusal needs no operator action and resolves itself once the absence is
  # corroborated over time (see `SyncReconciler`'s grace period). The next
  # scheduled sync re-evaluates from scratch.
  defp handle_sync_result({:error, :suspicious_bulk_deletion}, _integration) do
    {:discard, @bulk_deletion_refused}
  end

  # A 5xx is the remote failing, not the request being wrong, so it stays
  # retryable in `Base` — but the retry that matters is the next *cycle*, not
  # the next attempt. The three attempts span under a minute, far too short for
  # a broken server to recover, and a server that 5xxs persistently (as
  # Infomaniak's did for a whole day) exhausts them every cycle and raises a
  # permanent-failure admin alert each time about an outage no operator here
  # can fix. Discard and let the scheduled sync retry minutes later; the health
  # check is what surfaces a remote that never comes back.
  defp handle_sync_result({:error, reason}, _integration)
       when reason in [:server_error, :service_unavailable] do
    {:discard, @server_error}
  end

  # The host's breaker refused the cycle because the server had already been
  # failing, so nothing was sent and nothing about this integration was
  # learnt. The breaker is keyed by host, not by integration: on a shared
  # host one account's outage opens it for every account there. Retrying
  # inside Oban's minute would only be refused again and then page an
  # operator once the attempts ran out; the job snoozes past the breaker's
  # recovery window instead, as the Google, Outlook and Exchange sync workers
  # do, and is neither recorded against the integration nor counted by its
  # health state.
  defp handle_sync_result({:error, :circuit_open}, integration) do
    Logger.warning("CalDAV circuit breaker open; snoozing sync",
      calendar_integration_id: integration.id
    )

    {:snooze, circuit_open_snooze_seconds()}
  end

  # A calendar of many series whose turn to be read did not come: this node's
  # own load, and neither the server's nor the owner's fault.
  defp handle_sync_result({:error, :busy}, _integration), do: {:snooze, @busy_snooze_seconds}

  # The remote never answered: a read that timed out, a connection that failed,
  # or a server that took the connection and then went quiet. Same shape as the
  # 5xx above (the remote's condition, not the request's), and `Base` has
  # already retried the transport once with backoff before this. What Oban's
  # remaining attempts add is the same request against the same unreachable
  # host inside a single minute, ending in a permanent-failure alert about an
  # outage no operator here can act on: a host that was down for an hour
  # produced one such alert per sync cycle. Discard, and let the scheduled
  # sync pick the server up when it comes back; a server that stays away is
  # what the health check is for.
  defp handle_sync_result({:error, reason}, _integration)
       when reason in [:timeout, :server_unresponsive, :network_error] do
    {:discard, @server_unreachable}
  end

  # The server answered, past the read's byte budget. Retrying downloads the
  # same answer, and it is the size of the owner's calendar rather than a
  # fault an operator could fix, so it is an expected end of the job. The
  # health check surfaces the integration.
  defp handle_sync_result({:error, :response_too_large}, _integration),
    do: {:discard, @too_large}

  # The server listed events but sent none of them in a readable form. An
  # immediate retry gets the same listing, and no operator can change what the
  # server sends. The cached events stay as they are, and the health check
  # surfaces the integration.
  defp handle_sync_result({:error, :unreadable_calendar_data}, _integration),
    do: {:discard, @unreadable_data}

  # A calendar shared as busy times only that would not answer its
  # free-busy-query. Never a reason to reconnect: a 403 there means the share
  # changed, and discovery is what drops a calendar that is gone. Its last
  # busy times stay cached; the next cycle asks again.
  defp handle_sync_result({:error, {:free_busy_unreadable, _reason}}, _integration),
    do: {:discard, @free_busy_unreadable}

  # A 4xx there (415, 400…, and the modelled `:method_not_allowed`) is the
  # server refusing the request itself: the remaining attempts re-send the same
  # bytes for the same refusal, then page an operator about a server-side
  # condition no operator action can fix. A 3xx lands here too: the redirect is
  # never followed, and a provider in maintenance (Framagenda pointing every DAV
  # path at its status page) answers it on every attempt. `Http` has already
  # logged the status and the server's own explanation, and the health check
  # surfaces the integration.
  defp handle_sync_result({:error, reason} = result, _integration) do
    if CalDAVErrors.terminal_error?(reason) do
      {:discard, "#{@server_refused}: #{refusal(reason)}"}
    else
      result
    end
  end

  # The failures that flag the integration for reconnection record their own
  # reason with the flag (a rejection or a refused booking calendar once it is
  # believed), a refused calendar nothing books into is a completed cycle's
  # notice, and the deletion breaker's refusal resolves itself without the
  # owner, as do an outstanding booking check, an end change Tymeslot could not
  # follow, an open host breaker, which sent nothing to learn from, and a node
  # busy with other calendars. Every other failure is stored as the owner-facing
  # sentence, which the integration card shows while the sync is unhealthy. A
  # successful cycle clears it in `SyncHealth.record_outcome/2`.
  @recorded_elsewhere [
    :unauthorized,
    :forbidden,
    :booking_calendar_missing,
    :booking_calendar_refused,
    :no_calendar_paths,
    :suspicious_bulk_deletion,
    :booking_checks_outstanding,
    :end_change_not_followed,
    :circuit_open,
    :busy
  ]

  defp record_failure(_integration, {:error, {refused, _path}})
       when refused in [:calendar_refused, :meeting_type_calendar_refused],
       do: :ok

  defp record_failure(integration, {:error, reason}) when reason not in @recorded_elsewhere do
    CalendarIntegrationQueries.mark_sync_error(integration, CalDAVErrors.describe_error(reason))
  end

  defp record_failure(_integration, _result), do: :ok

  # Long enough to clear the longest `recovery_timeout` any CalDAV-based
  # breaker has (see `ProviderBreakers`), so the snoozed job wakes to a breaker
  # that will at least let it probe rather than to a second refusal.
  defp circuit_open_snooze_seconds do
    longest_ms =
      ProviderConfig.caldav_based_providers()
      |> Enum.map(&ProviderBreakers.config(:calendar, &1).recovery_timeout)
      |> Enum.max()

    div(longest_ms, 1_000) + 10
  end

  # The discard reason is what an operator reads on the job record, so it keeps
  # the status the owner-facing sentence leaves out.
  defp refusal({:unexpected_status, status}), do: "HTTP #{status}"
  defp refusal(reason), do: CalDAVErrors.describe_error(reason)

  # The provider rejects stored credentials for a reason the owner can act on
  # only once they know it. iCloud and Nextcloud only ever hold an app
  # password here, which is revoked by hand or with a change of the account
  # password, so the reason can name the likely cause; for any other server
  # it cannot be told apart from a changed login.
  defp rejected_credentials_reason("apple"),
    do:
      dgettext_noop(
        "integrations_calendar",
        "iCloud refused the stored app-specific password. It was most likely revoked, or your Apple ID password was changed, which revokes every app-specific password. Generate a new one and reconnect."
      )

  defp rejected_credentials_reason("nextcloud"),
    do:
      dgettext_noop(
        "integrations_calendar",
        "Nextcloud refused the stored app password. It was most likely revoked, or the account password was changed. Create a new app password and reconnect."
      )

  defp rejected_credentials_reason(_provider),
    do:
      dgettext_noop(
        "integrations_calendar",
        "CalDAV server rejected the stored credentials. Please reconnect the integration."
      )
end
