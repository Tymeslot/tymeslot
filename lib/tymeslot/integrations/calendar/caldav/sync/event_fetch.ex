defmodule Tymeslot.Integrations.Calendar.CalDAV.Sync.EventFetch do
  @moduledoc """
  Fetches a window of events from CalDAV calendar paths and reconciles the
  result, including paths that have disappeared from the server.

  This is the path every sync tier eventually funnels into: Tier 3 uses it
  directly, Tier 2 falls back to it for a calendar whose CTag moved, and Tier 1
  for a calendar whose sync token expired or whose delta named events the
  server would not give the data of. Every tier walks the configured paths
  through `each_path/3`, so a missing calendar is handled the same way
  whichever tier found it.

  ## Missing paths

  A 404 on a calendar path is ambiguous, so the two cases are separated
  deliberately. The *booking* calendar (the one `CalendarPathResolver` resolves
  bookings to) disappearing
  needs the account owner to pick a different one, so it surfaces as
  `:booking_calendar_missing`. Any other path disappearing is routine — the
  owner deleted a calendar they had merely subscribed to — and is handled by
  dropping it from the integration so it is not re-fetched, and re-404ed, on
  every subsequent sweep.

  ## Refused paths

  A 403 is ambiguous too: some servers answer it for bad credentials, others
  for one calendar whose share was withdrawn or narrowed. A path read in the
  same walk settles it, since the credentials were accepted there. The refusal
  is then that calendar's own, reported as `{:calendar_refused, path}` (one
  that blocks times before one that does not), unless
  bookings are written to it (`Calendar.Blocking.booking_calendar?/2`), when
  the owner has to choose another: `:booking_calendar_refused` for the one
  the integration resolves bookings to, and
  `{:meeting_type_calendar_refused, path}` for one only a meeting type names.
  Only a walk that could read no path at all reports `:forbidden`.

  A refused path is never dropped, since its owner may share it again, and its
  cached events stay on the host's calendar grid until then. They block
  nothing on the booking page, which reads CalDAV live: while a calendar that
  blocks refuses to be read, the page offers no times at all
  (`Calendar.ReadRefusal`). The walk therefore returns which calendars were
  refused beside its result (`ReadRefusal.Reads`), also when another calendar failed
  and the result names that.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalDAV.Events, as: CalDAVEvents
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync.State
  alias Tymeslot.Integrations.Calendar.CalDAV.SyncReconciler
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads
  alias Tymeslot.Integrations.Calendar.Runtime.CalendarPathResolver
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Utils.UriUtils

  @typedoc """
  Outcome of a fetch. `:booking_calendar_missing`, `:booking_calendar_refused`,
  `{:meeting_type_calendar_refused, path}`, `{:calendar_refused, path}`,
  `:forbidden` and `:unauthorized` are reported rather than acted on: deciding
  what they mean for the job is the caller's business.
  """
  @type result :: :ok | {:error, term()}

  # Failures of one calendar's listing, which say nothing about the others.
  @one_calendar_failures [
    :suspicious_bulk_deletion,
    :unreadable_calendar_data,
    :response_too_large,
    :booking_checks_outstanding,
    :end_change_not_followed
  ]

  @doc """
  Fetches every configured path in full, then reconciles any that went
  missing.
  """
  @spec fetch_paths(struct(), map()) :: {result(), Reads.t()}
  def fetch_paths(integration, client) do
    each_path(integration, client, &fetch_path(integration, client, &1, []))
  end

  @doc """
  Syncs each configured path in turn with `sync_path`, then reconciles any
  that went missing.

  `sync_path` returns `:ok`, `:not_found` for a collection the server no
  longer has, or an error. The walk stops at the first error, but collects
  404s and 403s across all paths so the decision about each is made once with
  the full picture rather than per path.

  The exceptions are the deletion circuit breaker's refusal, and a listing that
  is too large or whose events could not be read: each concerns one calendar's
  listing and leaves that calendar's cache as it was, so the walk carries on
  with the remaining paths and reports the failure once it ends. Halting there
  would leave every later calendar unsynced for as long as that one listing
  stays bad.

  So is a calendar with a check of a missing booking still outstanding
  (`:booking_checks_outstanding`): the calendar the booking was moved to may
  be one of those left to read. Its events are in, so it is the result only
  when no calendar failed or was refused; the reads say so in any case
  (`checks_outstanding?`).

  A calendar with a booking that could not be given its event's new end
  (`:end_change_not_followed`) is read in full too, and its own token alone
  waits.
  """
  @spec each_path(struct(), map(), (String.t() -> result() | :not_found)) ::
          {result(), Reads.t()}
  def each_path(_integration, %{calendar_paths: []}, _sync_path),
    do: {{:error, :no_calendar_paths}, Reads.none()}

  def each_path(integration, client, sync_path) do
    walk = %{
      status: :ok,
      missing: [],
      refused: [],
      read: [],
      halted?: false,
      checks_outstanding?: false
    }

    walk =
      Enum.reduce_while(client.calendar_paths, walk, fn path, walk ->
        case sync_path.(path) do
          :ok ->
            {:cont, %{walk | read: [path | walk.read]}}

          :not_found ->
            {:cont, %{walk | missing: [path | walk.missing]}}

          {:error, :forbidden} ->
            {:cont, %{walk | refused: walk.refused ++ [path]}}

          {:error, reason} = error when reason in @one_calendar_failures ->
            {:cont,
             %{
               walk
               | status: graver(walk.status, error),
                 read: [path | walk.read],
                 checks_outstanding?:
                   walk.checks_outstanding? or reason == :booking_checks_outstanding
             }}

          # Ends the sync, and is its result whatever was refused before it.
          error ->
            {:halt, %{walk | status: error, halted?: true}}
        end
      end)

    booking_path = CalendarPathResolver.resolve(integration)
    status = with_refusals(walk, integration, booking_path)

    reads = reads(walk, client.calendar_paths, integration)

    {handle_missing_paths(integration, booking_path, walk.missing, status),
     %{reads | checks_outstanding?: walk.checks_outstanding?}}
  end

  # A refusal is the calendar's own only once another was read.
  defp reads(%{status: status, read: read}, paths, _integration)
       when read == [] or status == {:error, :unauthorized},
       do: Reads.unanswered(paths)

  # A refused calendar bookings are written to has the integration flagged.
  defp reads(walk, paths, integration) do
    refused = Enum.reject(walk.refused, &Blocking.booking_calendar?(integration, &1))

    %Reads{refused: refused, unanswered: paths -- (walk.read ++ walk.missing ++ refused)}
  end

  defp with_refusals(%{halted?: true, status: status}, _integration, _path), do: status
  defp with_refusals(%{refused: [], status: status}, _integration, _path), do: status
  defp with_refusals(%{read: []}, _integration, _path), do: {:error, :forbidden}

  defp with_refusals(%{refused: [first | _rest] = refused} = walk, integration, booking_path) do
    status = walk.status
    meeting_type_path = Enum.find(refused, &Blocking.booking_calendar?(integration, &1))

    cond do
      among?(refused, booking_path) ->
        {:error, :booking_calendar_refused}

      meeting_type_path ->
        {:error, {:meeting_type_calendar_refused, meeting_type_path}}

      # One that blocks closes the booking page, so it is the one to report.
      status in [:ok, {:error, :booking_checks_outstanding}] ->
        {:error, {:calendar_refused, ReadRefusal.closing(integration, refused) || first}}

      true ->
        status
    end
  end

  defp among?(paths, path), do: Enum.any?(paths, &UriUtils.uri_safe_match?(&1, path))

  # The deletion breaker's refusal comes first: of these failures it alone keeps
  # the daily full fetch due (`CalDAV.Sync`), which another must not hide.
  defp graver({:error, :suspicious_bulk_deletion} = refusal, _later), do: refusal
  defp graver({:error, _reason} = earlier, {:error, :booking_checks_outstanding}), do: earlier
  defp graver(_earlier, error), do: error

  @doc """
  Fetches and reconciles a single calendar path.

  Returns the bare `:not_found` sentinel when the collection is missing, for
  `each_path/3` to decide between dropping the path and flagging the
  integration.

  Options:

    * `:new_ctag` — a `getctag` value (Tier 2) to store as the path's sync
      token once the events have been reconciled.
    * `:new_sync_token` — a `DAV:sync-token` (Tier 1) to store the same way.

  Either is written only on success: a failed reconciliation must not advance
  the token past changes it never applied, nor past a missing booking whose
  check is still outstanding (`{:error, :booking_checks_outstanding}`).
  """
  @spec fetch_path(struct(), map(), String.t(), keyword()) :: result() | :not_found
  def fetch_path(integration, client, calendar_path, opts) do
    UnreadEvents.tracking(integration, calendar_path, :full, fn ->
      read_path(integration, client, calendar_path, opts)
    end)
  end

  defp read_path(integration, client, calendar_path, opts) do
    range_now = DateTime.utc_now()
    {start_time, end_time} = Sync.window(range_now)

    # Every failure is logged below, or by the caller, with the integration.
    case CalDAVEvents.fetch_listing(client, calendar_path, start_time, end_time, quiet: true) do
      {:ok, %{events: events} = listing} ->
        event_count = length(events)

        Logger.log(LogLevel.for_counts(event_count), "CalDAV full fetch completed",
          calendar_integration_id: integration.id,
          event_count: event_count,
          calendar_path: calendar_path
        )

        reconcile(integration, listing, {start_time, end_time, range_now}, calendar_path, opts)

      {:error, :not_found} ->
        :not_found

      # Auth failures and an open breaker are reported upwards for the caller
      # to act on, not logged here.
      {:error, reason} when reason in [:unauthorized, :forbidden, :circuit_open] ->
        {:error, reason}

      {:error, reason} ->
        Logger.log(FailureLevel.of(reason), "CalDAV sync failed",
          calendar_integration_id: integration.id,
          phase: "full fetch",
          calendar_path: calendar_path,
          error: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  defp reconcile(integration, listing, {start_time, end_time, range_now}, calendar_path, opts) do
    case SyncReconciler.process_full_fetch(
           integration,
           listing.events,
           start_time,
           end_time,
           range_now,
           calendar_path,
           unreadable_hrefs: listing.unreadable_hrefs
         ) do
      :ok ->
        State.put(integration, sync_token_opt(calendar_path, opts))
        :ok

      # The reconciler has logged the refusal, with the counts behind it.
      {:error, :suspicious_bulk_deletion} = refused ->
        refused

      # The events are in; only the token waits, so the next cycle asks again.
      {:error, :booking_checks_outstanding} = outstanding ->
        State.put(integration, [])
        outstanding

      {:error, reason} ->
        Logger.log(
          FailureLevel.of(reason),
          "CalDAV full fetch event processing failed; sync token NOT updated",
          calendar_integration_id: integration.id,
          calendar_path: calendar_path,
          error: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  defp sync_token_opt(calendar_path, opts) do
    case opts[:new_ctag] || opts[:new_sync_token] do
      nil -> []
      token -> [sync_token: {calendar_path, token}]
    end
  end

  defp handle_missing_paths(_integration, _booking_path, [], status), do: status

  # The booking calendar is the one the integration resolves bookings to,
  # not the first path: a selected read-only share can come first. It is
  # never deselected, since the page would then offer times whose bookings
  # fail to write; the owner is asked to pick another instead.
  defp handle_missing_paths(integration, booking_path, missing, status) do
    if among?(missing, booking_path) do
      {:error, :booking_calendar_missing}
    else
      remove_missing_paths(integration, missing)
      status
    end
  end

  defp remove_missing_paths(integration, missing) do
    Logger.warning("CalDAV calendar paths no longer exist on server; removing from sync",
      calendar_integration_id: integration.id,
      missing_count: length(missing)
    )

    case Selection.remove_missing_paths(integration, missing) do
      {:ok, _updated} ->
        :ok

      {:error, :not_found} ->
        Logger.info("Integration gone before missing CalDAV calendar paths could be removed",
          calendar_integration_id: integration.id
        )

        :ok

      # Nothing was removed, so the next sync finds them missing again and
      # tries once more.
      {:error, reason} ->
        Logger.error("Failed to remove missing CalDAV calendar paths",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        :ok
    end
  end
end
