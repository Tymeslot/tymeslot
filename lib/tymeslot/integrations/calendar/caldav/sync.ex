defmodule Tymeslot.Integrations.Calendar.CalDAV.Sync do
  @moduledoc """
  Runs a full or incremental sync of a CalDAV calendar integration.

  ## Sync Tiers

  CalDAV servers vary widely in their protocol support. The tier is probed once
  per integration and stored in `caldav_sync_tier`:

  - **Tier 1** – Server supports `DAV:sync-token` (RFC 6578). A path with no
    token reads the current one as a property and fetches the sync window in
    full; from then on, a sync-collection REPORT carrying that token returns
    just the delta since that point.

  - **Tier 2** – Server supports `cs:getctag` (Apple/Sabre extension). A
    lightweight PROPFIND checks whether the CTag has changed, skipping the
    event fetch entirely when the calendar is unchanged.

  - **Tier 3** – Fallback: a full PROPFIND + REPORT calendar-query on every
    run. Required for basic servers supporting neither extension.

  Tiers 1 and 2 are scoped to a single collection, so each configured calendar
  path runs the tier's mechanism on its own, against its own entry in
  `caldav_sync_tokens`.

  The tier is chosen from what the server *advertises*, and some servers
  advertise `sync-collection` and then refuse every REPORT that uses it. A
  refusal on any path therefore demotes the integration to the best tier that
  does not need the extension, so a lying server costs one request rather than
  every sync.
  The daily forced full fetch clears the stored tier, so detection runs again
  and a server that refused once because it was genuinely unwell gets its delta
  sync back within a day.

  A server that does not answer the tier probe has not said what it supports.
  That cycle runs as Tier 3, which is correct on any server, and the stored
  tier is left as it was, so the next cycle asks again.

  ## Reporting rather than deciding

  Outcomes that need an operator- or owner-facing decision are *reported*, not
  acted on here: `{:error, :unauthorized}`, `{:error, :forbidden}` and a
  booking calendar missing or refused all travel back to the caller. Whether
  those mean "flag the integration and stop retrying" or something else is a
  job-scheduling policy question, and lives with the Oban worker that asked for
  the sync.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Integrations.Calendar.CalDAV.Errors
  alias Tymeslot.Integrations.Calendar.CalDAV.Events, as: CalDAVEvents
  alias Tymeslot.Integrations.Calendar.CalDAV.FreeBusy
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync.EventFetch
  alias Tymeslot.Integrations.Calendar.CalDAV.Sync.State
  alias Tymeslot.Integrations.Calendar.CalDAV.SyncCollectionReport
  alias Tymeslot.Integrations.Calendar.CalDAV.SyncReconciler
  alias Tymeslot.Integrations.Calendar.CalDAV.TierDetector
  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Calendar.Sync, as: CalendarSync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Profiles

  @typedoc """
  `:unauthorized`, `:forbidden`, `:booking_calendar_missing`,
  `:booking_calendar_refused`, `{:meeting_type_calendar_refused, path}`,
  `{:calendar_refused, path}` and `:circuit_open` are the reasons the caller is expected to interpret, and to log. A refused
  calendar (`Sync.EventFetch`) is the only one that was not synced: the others
  were read and applied. `:booking_checks_outstanding` is a sync that applied everything it read
  but has yet to learn whether a missing booking was deleted or moved
  (`CalDAV.MissingBookings`): no sync token went past it, so the next sync
  asks again. Anything else is a transport or server failure worth retrying.
  """
  @type result :: :ok | {:error, term()}

  # A tier, token or CTag probe that fails with one of these ends the sync it
  # was for (of one path, or of all): the full fetch it would fall back to
  # would be refused alike.
  @final_probe_failures [:unauthorized, :forbidden, :circuit_open]

  @doc """
  Syncs one integration, broadcasting completion to the owner's dashboard.

  Pending local changes are replayed *before* remote changes are fetched. That
  ordering is what preserves local edits across transient network failures: a
  subsequent pull cannot clobber a local change that has not reached the server
  yet if the push happens first.

  Passing `force_full_fetch?: true` skips tier handling entirely: a plain
  calendar-query REPORT runs against every configured path, then every sync
  token is reset and the full-sync timestamp recorded, also when a missing
  booking's check is left outstanding.
  """
  @spec run(struct(), boolean()) :: result()
  def run(integration, force_full_fetch?) do
    integration =
      State.follow_timezone(integration, Profiles.get_user_timezone(integration.user_id))

    client = CaldavCommon.client_for_integration(integration)

    # Changes queued earlier go out whatever this run finds to pull.
    OfflineQueue.flush(integration, client)

    free_busy = ProviderCommon.caldav_free_busy_paths(integration)

    integration
    |> sync_events(client, free_busy, force_full_fetch?)
    |> first_failure(refresh_free_busy(integration, client, free_busy))
  end

  defp sync_events(integration, client, free_busy, force_full_fetch?) do
    case syncable(client, free_busy) do
      :free_busy_only ->
        :ok

      client ->
        if force_full_fetch? do
          broadcast_on_success(integration, forced_full_fetch(integration, client))
        else
          run_tiered(integration, client)
        end
    end
  end

  defp first_failure(:ok, free_busy_result), do: free_busy_result

  # The caller takes these two for a completed sync, which one that could not
  # read the busy times is not.
  defp first_failure({:error, :booking_checks_outstanding}, {:error, _reason} = failure),
    do: failure

  defp first_failure({:error, {:calendar_refused, _path}}, {:error, _reason} = failure),
    do: failure

  defp first_failure(events_failure, _free_busy_result), do: events_failure

  # A calendar shared as busy times only has no events to mirror: its busy
  # periods, read through the free-busy-query REPORT, are cached `busy_only`
  # under its path so the published feed and the availability audit see what
  # the booking page does. A well-formed answer with no periods empties them.
  # A refused or unreadable answer (a 403 here means the share narrowed or was
  # revoked, not that the credentials are bad) leaves the last periods in
  # place, and is reported as this calendar's own failure rather than one
  # reconnecting could fix. The booking page reads the calendar itself, and
  # offers no times while it cannot (`Runtime.EventFetcher`). A 401 is
  # the account's credentials, as on any other read, and a cache write that
  # fails is this sync's own failure; both travel back as they are.
  #
  # A calendar that stopped being free/busy only (the share was widened, or
  # it was deselected or removed) is no longer read this way, so the busy
  # periods cached for it are dropped in the same run. The ordinary sync
  # writes no `busy_only` rows for a CalDAV calendar, so nothing else is.
  defp refresh_free_busy(integration, client, paths) do
    with :ok <- clear_widened(integration, paths) do
      read_free_busy(integration, client, paths)
    end
  end

  defp clear_widened(integration, free_busy) do
    case CalendarSync.drop_role_except(integration, EventRole.busy_only(), free_busy) do
      {:ok, _count} ->
        :ok

      {:error, reason} = error ->
        log_sync_error(integration, "free/busy cache write", reason)
        error
    end
  end

  defp read_free_busy(_integration, _client, []), do: :ok

  defp read_free_busy(integration, client, paths) do
    {range_start, range_end} = CalendarSync.window()
    synced_at = DateTime.utc_now()

    Enum.reduce_while(paths, :ok, fn path, outcome ->
      case CalDAVEvents.fetch_free_busy(client, path, range_start, range_end, quiet: true) do
        {:ok, periods} ->
          periods
          |> FreeBusy.to_cached_events(integration.id, path, synced_at)
          |> then(&store_free_busy(integration, path, &1))
          |> continue_free_busy(outcome)

        {:error, :unauthorized} = error ->
          log_sync_error(integration, "free/busy refresh", :unauthorized)
          {:halt, error}

        {:error, reason} ->
          log_sync_error(integration, "free/busy refresh", reason)
          {:cont, first_failure(outcome, {:error, {:free_busy_unreadable, reason}})}
      end
    end)
  end

  defp continue_free_busy(:ok, outcome), do: {:cont, outcome}
  defp continue_free_busy({:error, _reason} = error, _outcome), do: {:halt, error}

  defp store_free_busy(integration, path, events) do
    case CalendarSync.full_refresh_for_calendar(
           integration,
           path,
           EventRole.busy_only(),
           events
         ) do
      {:ok, _count} ->
        :ok

      {:error, reason} = error ->
        log_sync_error(integration, "free/busy cache write", reason)
        error
    end
  end

  # The paths whose events the sync mirrors: every one but those shared as
  # busy times only. An integration with nothing else has no events to sync,
  # which is not the "no calendar selected" failure an empty list means.
  defp syncable(client, free_busy) do
    case client.calendar_paths -- free_busy do
      [] when free_busy != [] -> :free_busy_only
      paths -> %{client | calendar_paths: paths}
    end
  end

  defp run_tiered(integration, client) do
    case detect_tier(integration, client) do
      {:ok, tier, updated} ->
        broadcast_on_success(updated, dispatch(updated, client, tier))

      {:error, _reason} = error ->
        error
    end
  end

  defp broadcast_on_success(integration, result) do
    if applied?(result),
      do: SyncBroadcast.broadcast_sync_complete(integration.user_id, integration.id)

    result
  end

  # Whether everything the server let the sync read was applied.
  defp applied?(:ok), do: true
  defp applied?({:error, :booking_checks_outstanding}), do: true
  defp applied?({:error, :booking_calendar_refused}), do: true
  defp applied?({:error, {:meeting_type_calendar_refused, _path}}), do: true
  defp applied?({:error, {:calendar_refused, _path}}), do: true
  defp applied?({:error, _reason}), do: false

  # ---------------------------------------------------------------------------
  # Forced full fetch
  # ---------------------------------------------------------------------------

  # Runs a calendar-query REPORT against every configured path, ignoring the
  # tier, then resets the sync tokens and records the full-sync timestamp.
  #
  # Tier 1 delta sync and Tier 2 CTag checks can silently miss events that were
  # already on the server when the initial sync ran, so a plain calendar-query
  # REPORT is the only way to re-establish ground truth. Clearing every path's
  # sync token makes the next normal sync rebuild its state from scratch, which
  # can self-heal a server whose own sync tracking has drifted; clearing them
  # path by path would leave the rest to carry the drift on. Clearing the tier
  # forces re-detection, which is otherwise one-shot and would never notice a
  # server upgrade that adds sync-collection support.
  #
  # A booking check left outstanding is no reason to repeat all of that at the
  # next sweep: every event read was applied. The tokens are cleared then too,
  # since a stored one may already be past the deletion, and only a full
  # listing is sure to show the event missing again. A calendar without a
  # token is read in full until its checks are settled.
  #
  # Nor is a calendar that refuses access: every other one was read, and the
  # refusal may last for as long as its owner withholds the share.
  @spec forced_full_fetch(struct(), map()) :: result()
  defp forced_full_fetch(integration, client) do
    result = EventFetch.fetch_paths(integration, client)

    # Any other failure is logged where it happened, or by the caller that
    # acts on it.
    if applied?(result) do
      # EventFetch has already stamped per-path state; this final write
      # takes precedence and carries the force-specific columns.
      State.put(integration,
        clear_sync_tokens: true,
        last_full_sync_at: DateTime.utc_now(:second),
        sync_tier: nil
      )

      Logger.info("CalDAV forced full fetch completed",
        calendar_integration_id: integration.id,
        paths: length(client.calendar_paths)
      )
    end

    result
  end

  # ---------------------------------------------------------------------------
  # Tier detection and dispatch
  # ---------------------------------------------------------------------------

  defp detect_tier(%{caldav_sync_tier: nil} = integration, client) do
    case TierDetector.detect(integration, client) do
      {:ok, tier} ->
        Logger.info("CalDAV sync tier detected",
          calendar_integration_id: integration.id,
          tier: tier
        )

        {:ok, tier, State.put_tier(integration, tier)}

      {:error, reason} when reason in @final_probe_failures ->
        {:error, reason}

      {:error, reason} ->
        log_sync_error(integration, "tier detection", reason)
        {:ok, 3, integration}
    end
  end

  defp detect_tier(%{caldav_sync_tier: tier} = integration, _client), do: {:ok, tier, integration}

  defp dispatch(integration, client, 1), do: tier1(integration, client)
  defp dispatch(integration, client, 2), do: tier2(integration, client)
  defp dispatch(integration, client, _tier), do: EventFetch.fetch_paths(integration, client)

  # ---------------------------------------------------------------------------
  # Tier 1: sync-collection REPORT (delta sync via DAV:sync-token)
  # ---------------------------------------------------------------------------

  defp tier1(integration, client) do
    case EventFetch.each_path(integration, client, &tier1_path(integration, client, &1)) do
      {:error, {:sync_collection_refused, reason}} ->
        demote_from_tier1(integration, client, reason)

      result ->
        result
    end
  end

  defp tier1_path(integration, client, path) do
    calendar_url = UrlBuilder.build_calendar_url(client.base_url, path)

    case State.sync_token(integration, path) do
      nil -> tier1_initial(integration, client, path, calendar_url)
      sync_token -> tier1_delta(integration, client, path, calendar_url, sync_token)
    end
  end

  # A path with no token yet: after the upgrade that introduced per-path
  # tokens, on a newly selected calendar, after a 410, and on every path after
  # the daily forced full fetch clears them all. A path whose delta was too
  # large to read restarts here too, with its old token still stored. The
  # initial sync-collection REPORT RFC 6578 offers for this returns the
  # collection's entire history with every event body inline and no time
  # range, which on a large calendar is enough to take the node down, and the
  # token it would have produced is only stored after processing, so the same
  # request then repeats every cycle. Reading the token as a property and fetching the sync window costs
  # the same as a Tier 3 run.
  #
  # The token is read *before* the fetch. A change made while the fetch runs
  # is then newer than the token and comes back in the next delta, where
  # applying it again is harmless; read afterwards, that change would be
  # skipped for good.
  #
  # A server that answers the probe without a token has no sync-collection to
  # offer, whatever its property list advertised: `TierDetector` takes the
  # element's presence at face value, and a server that does not support it
  # lists it under a 404 propstat all the same. Fetching without a token would
  # leave the path tokenless for good, and every cycle would repeat this full
  # fetch where Tier 2 costs one CTag PROPFIND. The empty probe is what
  # demotes the path.
  defp tier1_initial(integration, client, path, calendar_url) do
    case SyncCollectionReport.fetch_sync_token(calendar_url, client) do
      {:ok, nil} ->
        {:error, {:sync_collection_refused, :no_sync_token}}

      {:ok, sync_token} ->
        EventFetch.fetch_path(integration, client, path, new_sync_token: sync_token)

      {:error, :not_found} ->
        :not_found

      {:error, reason} when reason in @final_probe_failures ->
        {:error, reason}

      # The token is an optimisation: without one the path still syncs in
      # full and asks again next cycle.
      {:error, reason} ->
        log_sync_error(integration, "Tier 1 sync token probe", reason)
        EventFetch.fetch_path(integration, client, path, [])
    end
  end

  defp tier1_delta(integration, client, path, calendar_url, sync_token) do
    case SyncCollectionReport.fetch(client, calendar_url, sync_token) do
      {:ok, {events, deleted_hrefs, new_sync_token}} ->
        changed_count = length(events)
        deleted_count = length(deleted_hrefs)

        Logger.log(
          LogLevel.for_counts([changed_count, deleted_count]),
          "CalDAV Tier 1 sync fetched changes",
          calendar_integration_id: integration.id,
          calendar_path: path,
          changed_count: changed_count,
          deleted_count: deleted_count
        )

        apply_tier1_delta(integration, path, events, deleted_hrefs, new_sync_token)

      {:error, :sync_token_expired} ->
        Logger.info("CalDAV sync token expired; falling back to full fetch",
          calendar_integration_id: integration.id,
          calendar_path: path
        )

        # Cleared first, so a failed restart leaves the path tokenless rather
        # than holding a token the server has already refused.
        State.put(integration, sync_token: {path, nil})
        tier1_initial(integration, client, path, calendar_url)

      # The server named the changed resources but gave their calendar data
      # neither inline nor by href, so the delta cannot be applied. The token
      # is deliberately kept: it stays valid, and the next cycle is offered the
      # same changes again, so nothing is lost if this fetch fails or reads
      # only some of the events.
      {:error, :calendar_data_withheld} ->
        Logger.info("CalDAV sync-collection data unavailable; falling back to full fetch",
          calendar_integration_id: integration.id,
          calendar_path: path
        )

        EventFetch.fetch_path(integration, client, path, [])

      # A bulk change on the server produced a delta too large to parse, and
      # it was abandoned mid-transfer. Keeping the token would ask for the same
      # delta every cycle until the daily forced full fetch, so the path
      # restarts from a token read now, as a tokenless path does. Nothing is
      # lost: the fetch that follows reads the sync window as it stands, and a
      # change made during it comes back in the next delta. The old token is
      # not cleared first, so a failed restart leaves the path where it was.
      {:error, :response_too_large} ->
        Logger.warning("CalDAV sync-collection delta too large; restarting from a fresh token",
          calendar_integration_id: integration.id,
          calendar_path: path,
          max_delta_bytes: SyncCollectionReport.max_delta_bytes()
        )

        tier1_initial(integration, client, path, calendar_url)

      {:error, :not_found} ->
        :not_found

      {:error, reason} ->
        if Errors.unsupported_request?(reason) do
          {:error, {:sync_collection_refused, reason}}
        else
          log_unless_actionable(integration, "Tier 1 sync", reason)
          {:error, reason}
        end
    end
  end

  # The tier is chosen from what the server *advertises*: `TierDetector` reads
  # the property list and believes it. Some servers advertise `sync-collection`
  # and then refuse every REPORT that uses it — Infomaniak answers 500 — and
  # because the stored tier was never revisited, such an integration retried the
  # same refused request every cycle and synced only on the daily forced full
  # fetch. Weeks of that look exactly like a calendar that has stopped working,
  # because it has.
  #
  # So fall back to the best tier that does not need it, and record the demotion
  # so the rest of the day stops asking. The daily forced full fetch clears the
  # stored tier, so detection runs again tomorrow: a server that refused once
  # because it was genuinely having a bad minute gets its delta sync back within
  # a day, at the cost of one wasted request. That is the right way round —
  # losing delta sync for a day is cheap, and syncing nothing for a fortnight is
  # not.
  #
  # A refusal on any one path demotes the whole integration rather than that
  # path alone. The tier is stored per integration, and one awkward calendar on
  # an otherwise capable server then costs the others their delta for a day,
  # which Tier 2's per-path CTag check keeps cheap; what it must never do is
  # fail the sync.
  #
  # A fallback probe the server does not answer leaves the tier as it is, and
  # this cycle fetches in full. An open host breaker ends the cycle instead.
  defp demote_from_tier1(integration, client, reason) do
    case TierDetector.detect_without_sync_collection(integration, client) do
      {:ok, tier} ->
        Logger.warning("CalDAV server refused sync-collection it advertised; falling back",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason),
          tier: tier
        )

        integration
        |> State.put_tier(tier)
        |> dispatch(client, tier)

      {:error, probe_reason} when probe_reason in @final_probe_failures ->
        {:error, probe_reason}

      {:error, probe_reason} ->
        log_sync_error(integration, "Tier 1 fallback probe", probe_reason)
        dispatch(integration, client, 3)
    end
  end

  defp apply_tier1_delta(integration, path, events, deleted_hrefs, new_sync_token) do
    case SyncReconciler.process_tier1(integration, events, deleted_hrefs) do
      :ok ->
        State.put(integration, sync_token: {path, new_sync_token})
        :ok

      # A delta reports a deletion once, so the token waits for the check.
      {:error, :booking_checks_outstanding} = outstanding ->
        State.put(integration, [])
        outstanding

      {:error, reason} ->
        Logger.log(
          FailureLevel.of(reason),
          "CalDAV Tier 1 event processing failed; sync token NOT updated",
          calendar_integration_id: integration.id,
          calendar_path: path,
          error: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Tier 2: getctag check + conditional full fetch
  # ---------------------------------------------------------------------------

  defp tier2(integration, client) do
    EventFetch.each_path(integration, client, &tier2_path(integration, client, &1))
  end

  defp tier2_path(integration, client, path) do
    calendar_url = UrlBuilder.build_calendar_url(client.base_url, path)

    case SyncCollectionReport.fetch_ctag(calendar_url, client) do
      {:ok, current_ctag} ->
        ctag_result(integration, client, path, current_ctag)

      {:error, :not_found} ->
        :not_found

      {:error, reason} when reason in @final_probe_failures ->
        {:error, reason}

      {:error, reason} ->
        # A CTag probe is an optimisation, not the sync itself: if it fails for
        # any other reason, fetching everything still produces a correct result.
        log_sync_error(integration, "Tier 2 CTag check", reason)
        EventFetch.fetch_path(integration, client, path, [])
    end
  end

  defp ctag_result(integration, client, path, current_ctag) do
    stored_ctag = State.sync_token(integration, path)

    if current_ctag == stored_ctag and not is_nil(stored_ctag) do
      Logger.debug("CalDAV CTag unchanged; skipping event fetch",
        calendar_integration_id: integration.id,
        calendar_path: path
      )

      State.put(integration, [])
      :ok
    else
      EventFetch.fetch_path(integration, client, path, new_ctag: current_ctag)
    end
  end

  # Auth failures, a missing booking calendar and an open host breaker are
  # reported upwards for the caller to act on, and logging them here would
  # double up on the log line the caller writes when it does.
  defp log_unless_actionable(_integration, _phase, reason)
       when reason in [:unauthorized, :forbidden, :booking_calendar_missing, :circuit_open],
       do: :ok

  defp log_unless_actionable(integration, phase, reason),
    do: log_sync_error(integration, phase, reason)

  defp log_sync_error(integration, phase, reason) do
    Logger.log(FailureLevel.of(reason), "CalDAV sync failed",
      calendar_integration_id: integration.id,
      phase: phase,
      error: LogFormat.reason(reason)
    )
  end
end
