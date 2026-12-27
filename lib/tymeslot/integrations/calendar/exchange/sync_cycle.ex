defmodule Tymeslot.Integrations.Calendar.Exchange.SyncCycle do
  @moduledoc """
  One sync cycle of an Exchange mailbox into the local event cache, with no
  knowledge of the job running it.

  ## Two reads, two halves of the cache

  EWS answers the two questions this product asks with two different
  operations, and neither subsumes the other (see
  `Tymeslot.Integrations.Calendar.Exchange.Provider`):

    * `GetUserAvailability` says **when the mailbox is busy**, with recurring
      series expanded server-side. Its intervals carry no identity at all, so
      they are stored under a synthesised uid as `busy_only` rows, the only
      rows a sync writes that block a slot.
    * `FindItem` + a batched `GetItem` say **what each event is**: subject,
      location, change key. Those become `display_only` rows, which the
      dashboard grid renders and which block nothing, because a recurring
      master's dates describe only its own first occurrence and would free up
      every later one.

  Both reads go through the provider's explicitly-named live functions,
  `Provider.read_busy_intervals/2` and `Provider.list_calendar_items/2`, never
  through `Provider.list_events/2`, which is the availability
  callback and reads the cache these two write, so calling it from here would
  have a sync re-persist whatever the last sync left behind.

  A third kind of row exists between two cycles: an event the dashboard
  calendar has just created, moved here or given a new time blocks under the
  `both` role until the next availability read covers it
  (`Exchange.StandInQueries`).

  Both halves belong to the same integration, so neither is replaced through
  the unscoped full refresh: that one deletes *every* row an integration
  holds, which would have each half wipe the other's on every cycle. The
  item half is replaced by role (`Calendar.Sync.full_refresh_for_role/4`),
  and the busy half mailbox by mailbox (`full_refresh_for_calendar/4`), since
  the login's busy time is read beside that of other people's mailboxes it
  blocks on.

  The availability read runs first. The login's own read failing ends the
  run without writing anything. Another person's mailbox failing, in either
  read, does not end it: that mailbox's last busy time and items stay in
  place, the rest of the cycle runs and completes as it would, stamps
  included, and the failure is the cycle's outcome. A mailbox that keeps refusing would otherwise stop
  the login's own items being read every cycle. The stamps stay honest:
  `last_external_sync_at` is read as "the items and the login's busy time
  are current" (the grid's freshness, the sweep's cadence, an event's
  absence from the item rows), all of which this cycle read, and the
  refused mailbox is named in `sync_error` beside it, as a CalDAV calendar
  shared as busy times only is (`CalDAV.Sync`).

  The item read failing afterwards costs the grid its freshness and nothing
  more, which is the right way round: the busy rows are already written and
  correct.

  That later failure still ends the run, though, and deliberately: `sync/1`
  short-circuits, so the busy rows stay written but the availability cache is
  *not* invalidated and `last_external_sync_at` does *not* advance. What that
  costs is a freshness indicator that lags by one cycle, and no more. It
  cannot cause a double booking: the availability cache has a short TTL, and
  the conflict check a booking runs reads the cached provider rows the busy
  write just replaced rather than anything the invalidation controls. Stamping
  and invalidating on the way out of a failing run would buy that one
  indicator at the price of an error path that also writes, so the
  short-circuit stands. The job's verdict is the error, and Oban retries the
  item read.

  ## Both halves read as far ahead as a booking can fall

  The cache is all that blocks a time, so the availability read covers
  `Sync.booking_window/1`: past the plain sync window a series session would
  otherwise be offered over an event already in the mailbox. The item read
  covers the same range, because an interval is recognised as a booking's own
  only through the booking's item (`Exchange.IntervalItemQueries`): cached
  without one, a session far ahead would stand in its own way, its free seats
  closed.

  ## The item half syncs incrementally, and re-reads in full once a day

  `SyncFolderItems` gives each folder a change feed behind a state token, so an
  ordinary cycle asks what changed rather than re-reading the window. A folder
  the feed reports nothing for is skipped entirely: no `FindItem`, no
  `GetItem`. One that reports changes costs a batched `GetItem` for the
  changed ids alone, and the deletions the feed states are applied by
  `provider_event_id`.

  Three things make that safe rather than merely cheaper, and all three matter.

  **The feed has no time window.** `SyncFolderItems` answers for the whole
  folder, so a change ten years out arrives like one next week. Changed items
  are fetched and then filtered to the sync window here; one that falls outside
  it is deleted from the cache rather than ignored, because an item *moved* out
  of the window has to stop being cached and the feed cannot say which of the
  two happened.

  **A moving window is not a change.** The window (`Sync.booking_window/1`)
  is counted from *now*, so it slides daily, and an item that slides into it
  never appears in the feed: nothing about it changed. Only the full re-read
  can pick those up, which is why one runs when `last_full_sync_at` is older than
  `@full_item_sync_after_seconds` — and why that interval must stay well under
  the window's own width, so an item cannot cross the whole edge unseen.

  **A token is bootstrapped once, never refreshed by a full read.** The first
  cycle for a folder does the full windowed read *and* drains the feed to
  establish a token, discarding the changes the full read already covered.
  Later full re-reads leave the token alone, so the next incremental cycle
  replays changes the full read has already applied. That replay is harmless
  because both halves are idempotent: an upsert rewrites a row that is already
  right, and a delete of a row that is already gone is a no-op. Re-bootstrapping
  on every full read would instead cost a whole-folder enumeration each time.

  A token the server later refuses (`ErrorInvalidSyncStateData` and its
  version sibling, classified by `Exchange.ItemSync.invalid_sync_state?/1`) is
  the one failure that recovers rather than being reported. The token is
  dropped and this cycle falls through to the full read, which re-bootstraps
  it. Reporting it instead would stall the folder permanently: the refusal
  would repeat every cycle, `last_external_sync_at` would never advance, so
  the fallback sweep would keep re-enqueueing it, and the availability half
  would be re-read in full each time for a grid half that could never succeed.

  ## A day the server will not list

  EWS lists only so many items at once, and a single day can hold more
  (`Exchange.ItemDiscovery`). The full read then takes in everything else, and
  what the server did list of that day, and leaves the rows it holds for it.
  The cycle completes, so the login's busy time and the rest of the grid stay
  current, and a change to that day still comes with the feed. The read counts
  as the day's full read, so the listing is not tried again on every cycle.
  `items_unlisted_at` remembers it, and until a full read has listed
  everything each cycle's outcome is `{:error, :items_unlisted}`, for the
  owner to be told.

  The busy half has no incremental form — `GetUserAvailability` takes a window
  and answers intervals, with no token and no change feed — so it re-reads and
  replaces wholesale on every cycle.

  ## What this cycle deliberately does not do

  It calls neither reconciliation primitive, and the two are skipped for
  different reasons.

  `Calendar.Sync.reconcile_deletions/3` is the one that can cancel. A ref
  naming no `provider_event_id` falls back to the `uid`, which reaches
  `Meetings.ExternalCalendarChanges.find_linked_meeting/3` and can mark a
  real confirmed booking `"externally_deleted"`, notifying both parties.
  Every busy row written here carries a synthesised uid and no provider event
  id, which is exactly the shape that fallback resolves. The busy half never
  computes a vanished set to hand it: `full_refresh_for_calendar/4` replaces
  a mailbox's rows wholesale, so a disappeared interval is a silent cache
  deletion.
  Not calling it is the structural half of the defence; the other half is the
  namespace `Exchange.IntervalNormaliser` puts on those uids.

  The incremental item half *does* know which items vanished, and still does
  not call it. Those deletions are applied straight to the cache by
  `provider_event_id`. Cancelling a Tymeslot booking because its mirror row
  left an external calendar is a decision for the providers that own the
  booking, and this one does not: a `display_only` row blocks nothing, so
  removing it costs the grid an entry and no more.

  `Calendar.Sync.post_commit_reconciliation/2` could not cancel anything even
  if it ran: it walks the events *present* in the sync rather than vanished
  ones, and signals `:modified`, never `:deleted`. It is skipped on
  `SyncIcsCalendarWorker`'s narrower grounds instead: a read-only mirror of
  someone else's mailbox has no business rewriting Tymeslot meetings whose
  times moved. Its other two effects, the availability-cache invalidation and
  the grid broadcast, are wanted and are done directly by `run/1`.

  That pass matches on any shared identifier, uid included, so a synthesised
  row is a candidate like any other. The namespacing of those uids
  (`Exchange.IntervalNormaliser`) is what keeps them from colliding with a
  real booking.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.DelegatedMailboxes
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.IntervalNormaliser
  alias Tymeslot.Integrations.Calendar.Exchange.ItemCache
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Integrations.Calendar.Exchange.StandInQueries
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast

  @busy_only EventRole.busy_only()
  @display_only EventRole.display_only()

  @doc """
  Runs one sync cycle of the Exchange integration `integration`: the
  availability half, then the item half, then the bookkeeping of a
  completed cycle (the availability cache, the grid broadcasts and the sync
  stamps).

  Returns `:ok`, or `{:error, reason}` in the CalDAV vocabulary
  `Exchange.Client` answers in, plus `:no_mailbox_address`,
  `{:empty_feed_with_populated_cache, role}`, `:items_unlisted` and
  `{:delegated_mailbox_unreachable, address, reason}`. Nothing is recorded
  against the integration on a failure: what a failure means is the
  caller's. A failure of another person's mailbox alone is returned after
  the cycle has completed for the rest, and always as
  `{:delegated_mailbox_unreachable, address, reason}`
  (`DelegatedMailboxes.read_failure/2`), so it is never taken for a failure
  of the login's own. `:items_unlisted` is returned after a completed cycle
  too, when no such failure is there to tell of.
  """
  @spec run(CalendarIntegrationSchema.t()) :: :ok | {:error, term()}
  def run(%CalendarIntegrationSchema{} = integration) do
    with {:ok, uids, item_read, delegated_failure} <- sync(integration) do
      complete(integration, uids, item_read)
      delegated_failure || listing_outcome(integration, item_read)
    end
  end

  defp listing_outcome(_integration, :full), do: :ok
  defp listing_outcome(_integration, :full_but_unlisted), do: {:error, :items_unlisted}
  defp listing_outcome(%{items_unlisted_at: nil}, :incremental), do: :ok
  defp listing_outcome(_integration, :incremental), do: {:error, :items_unlisted}

  # The order is the design, not an accident: availability first, and a
  # failure of the login's own read stops the run before the item half is
  # touched. A delegated mailbox's failure does not: it is carried to the end
  # of a cycle that otherwise completes.
  defp sync(integration) do
    {from, to} = Sync.booking_window()

    with {:ok, busy_uids, busy_failure} <- refresh_busy_intervals(integration, from, to),
         {:ok, item_uids, item_read, item_failure} <- refresh_items(integration, from, to) do
      {:ok, busy_uids ++ item_uids, item_read, busy_failure || item_failure}
    end
  end

  # --- The availability half ---

  # Each mailbox read is cached under a calendar of its own
  # (`IntervalNormaliser`): the login's under `"mailbox"`, another person's
  # under its calendar that blocks. So each is replaced on its own, guarded
  # on its own rows, and one mailbox's failure costs no other its freshness.
  #
  # A delegated mailbox whose read failed, or came back empty over the rows
  # it holds, keeps its last rows, which block on: the side that keeps time
  # blocked, as a CalDAV calendar shared as busy times only keeps its busy
  # periods (`CalDAV.Sync`). The first such failure is handed back beside
  # the uids written, for the cycle to report once it has completed. A
  # calendar not read at all (switched to show, off, or gone from the list)
  # has its rows dropped.
  #
  # The login's own read failing fails the read before anything is written:
  # nothing it would leave behind can be trusted over the rows it holds. Its
  # rows failing to be written fail it too.
  defp refresh_busy_intervals(integration, from, to) do
    read_at = DateTime.utc_now()
    context = %{calendar_integration_id: integration.id, synced_at: read_at}

    with {:ok, reads} <-
           Provider.read_busy_intervals(integration, start_time: from, end_time: to),
         {:ok, _dropped} <-
           Sync.drop_role_except(integration, @busy_only, Enum.map(reads, &elem(&1, 0))) do
      reads
      |> Enum.map(fn {calendar_id, read} ->
        {calendar_id, write_calendar(integration, calendar_id, read, context, {from, to})}
      end)
      |> outcome(integration, read_at)
    end
  end

  # Stand-ins are settled once the login's own rows are cached, but for those
  # in another person's calendar whose rows were not: each is covered by the
  # read of its own mailbox.
  defp outcome(written, integration, read_at) do
    case List.keyfind(written, IntervalNormaliser.mailbox_calendar_id(), 0) do
      {_mailbox, {:ok, _uids}} ->
        unread = for {calendar_id, {:error, _reason}} <- written, do: calendar_id
        StandInQueries.settle(integration.id, read_at, unread)
        uids = for {_calendar_id, {:ok, uids}} <- written, uid <- uids, do: uid
        {:ok, uids, Enum.find_value(written, &failure(integration, &1))}

      {_mailbox, {:error, _reason} = error} ->
        error
    end
  end

  defp write_calendar(integration, calendar_id, {:ok, intervals}, context, window) do
    with {:ok, events} <- IntervalNormaliser.normalise_intervals(intervals, context),
         {:guard, :ok} <-
           {:guard,
            Sync.refuse_empty_over_populated(
              integration,
              {:calendar, calendar_id, @busy_only},
              events,
              window
            )},
         {:ok, _count} <-
           Sync.full_refresh_for_calendar(integration, calendar_id, @busy_only, events) do
      {:ok, Enum.map(events, & &1.uid)}
    else
      {:guard, {:error, reason}} -> {:error, {reason, @busy_only}}
      {:error, _reason} = error -> error
    end
  end

  defp write_calendar(_integration, _calendar_id, {:error, _reason} = error, _context, _window),
    do: error

  # Every calendar but the login's own mailbox is another person's here, so
  # its failure, in the read or in caching it, names that person's mailbox
  # and is never taken for the login's own.
  defp failure(integration, {calendar_id, {:error, reason}}),
    do: {:error, DelegatedMailboxes.read_failure(owner_address(integration, calendar_id), reason)}

  defp failure(_integration, {_calendar_id, {:ok, _uids}}), do: nil

  defp owner_address(integration, calendar_id) do
    Enum.find_value(List.wrap(integration.calendar_list), fn calendar ->
      entry = CalendarEntry.normalize(calendar)
      if entry.id == calendar_id, do: entry.owner_address
    end)
  end

  # --- The grid half ---

  # One client config per selected calendar. A failure on any of the login's
  # own fails the item read rather than caching a partial view: half a
  # mailbox on the grid is a grid nobody can trust. A calendar of another
  # person's mailbox failing keeps its last rows and is carried to the end of
  # the cycle, as in the availability half (`ItemCache.delegated_failure/3`).
  #
  # Which of the two reads runs is decided per integration rather than per
  # folder, so a run is either a full replacement or a set of incremental
  # edits, never a mix. A mix would have `full_refresh_for_role/4` delete the
  # rows the incremental folders had just written: that call is scoped to the
  # role across the whole integration, not to one folder.
  #
  # Which of the two ran is reported alongside the uids, because
  # `last_full_sync_at` is the input `ItemCache.full_sync_due?/1` reads back to
  # schedule the next full read. Stamping it after an incremental cycle would
  # hold it permanently fresh and the daily full re-read would never come due
  # again, so items sliding into the window would never be picked up.
  #
  # `{:error, :full_sync_required, integration, pending}` is the incremental read asking
  # for the other one rather than failing, for one of two reasons. Either the
  # server refused a stored token, `ItemCache` has already dropped it, and the
  # integration handed back is the one without it, so the full read's
  # bootstrap re-establishes it; reporting the refusal instead would have the
  # folder fail identically every cycle, forever. Or the feed reported a
  # recurring series change it cannot apply item by item, and the integration
  # handed back is unchanged and `pending` holds the advanced tokens, which
  # the bootstrap stores once the full read has succeeded.
  defp refresh_items(integration, from, to) do
    if ItemCache.full_sync_due?(integration) do
      full_refresh_items(integration, from, to, %{})
    else
      case ItemCache.incremental_refresh(integration, from, to) do
        {:ok, uids, failure} ->
          {:ok, uids, :incremental, failure}

        {:error, :full_sync_required, integration, pending} ->
          full_refresh_items(integration, from, to, pending)

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp full_refresh_items(integration, from, to, pending) do
    read_at = DateTime.utc_now()

    with {:ok, read} <- fetch_all_calendars(integration, from, to),
         {:ok, _adopted} <- StandInQueries.adopt(integration.id, read.events),
         {:ok, uids} <-
           write(integration, read.events, {from, to},
             read_at: read_at,
             except_calendars: read.unread,
             unlisted: read.unlisted
           ) do
      ItemCache.bootstrap_sync_states(integration, pending)
      item_read = if read.unlisted == [], do: :full, else: :full_but_unlisted
      {:ok, uids, item_read, read.failure}
    end
  end

  # Answers the events read, the folders of other people's mailboxes that
  # could not be, the first of their failures, and the stretches of the folders
  # read that the server would not list.
  defp fetch_all_calendars(integration, from, to) do
    integration
    |> Provider.item_client_configs()
    |> Enum.reduce_while(
      {:ok, %{events: [], unread: [], unlisted: [], failure: nil}},
      fn client, {:ok, read} ->
        case fetch_one_calendar(integration, client, from, to) do
          {:ok, events, unlisted} ->
            {:cont,
             {:ok, %{read | events: read.events ++ events, unlisted: read.unlisted ++ unlisted}}}

          {:error, reason} = error ->
            skip_delegated(integration, client, reason, read) || {:halt, error}
        end
      end
    )
  end

  defp skip_delegated(integration, client, reason, read) do
    if failure = ItemCache.delegated_failure(integration, client, reason) do
      unread = [to_string(client.calendar_id) | read.unread]
      {:cont, {:ok, %{read | unread: unread, failure: read.failure || failure}}}
    end
  end

  defp fetch_one_calendar(integration, client, from, to) do
    context = ItemCache.item_context(integration, client)

    with {:ok, items, unlisted} <- Provider.list_readable_items(client, from, to),
         {:ok, events} <- Provider.normalise_events(items, context) do
      {:ok, events, for({from, to} <- unlisted, do: {context.provider_calendar_id, from, to})}
    end
  end

  # --- Writing ---

  # Guarded per role. Asking whether the integration holds *any* rows would
  # have a populated availability half veto an honestly empty grid half, and
  # the rows kept for folders that could not be read are not the ones being
  # replaced either. A server with too many items to list is not one that
  # answers with none, so nothing is guarded against then.
  defp write(integration, events, window, opts) do
    scope =
      case Keyword.fetch!(opts, :except_calendars) do
        [] -> @display_only
        unread -> {:role_except_calendars, @display_only, unread}
      end

    with {:guard, :ok} <- {:guard, guard(integration, scope, events, window, opts[:unlisted])},
         {:ok, _count} <- Sync.full_refresh_for_role(integration, @display_only, events, opts) do
      {:ok, Enum.map(events, & &1.uid)}
    else
      {:guard, {:error, reason}} -> {:error, {reason, @display_only}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp guard(integration, scope, events, window, []),
    do: Sync.refuse_empty_over_populated(integration, scope, events, window)

  defp guard(_integration, _scope, _events, _window, _unlisted), do: :ok

  # --- Completing ---

  defp complete(integration, uids, item_read) do
    Sync.invalidate_cache_for_user(integration)
    SyncBroadcast.broadcast_cache_update(integration.user_id, uids)

    mark_synced(integration, length(uids), item_read)
    SyncBroadcast.broadcast_sync_complete(integration.user_id, integration.id)
    :ok
  end

  # `last_full_sync_at` moves only when the item half actually re-read its
  # whole window. It is not a general "this sync succeeded" marker here:
  # `ItemCache.full_sync_stale?/1` reads it back to decide when the next full
  # read is due, so an incremental cycle that stamped it would keep resetting
  # the very clock it is measured against. `last_external_sync_at` is the
  # per-cycle marker, and the sweep's own Exchange cadence reads it.
  #
  # Clearing `sync_error` and `needs_reauth` is not done here: it belongs to
  # every provider's successful cycle alike, so `SyncHealth.record_outcome/2`
  # owns it at the job boundary.
  defp mark_synced(integration, count, item_read) do
    now = DateTime.utc_now(:second)

    attrs = Map.merge(%{last_external_sync_at: now}, full_read_stamp(item_read, now))

    case CalendarIntegrationQueries.update_sync_state(integration, attrs) do
      {:ok, _updated} ->
        Logger.log(LogLevel.for_counts(count), "Exchange calendar refreshed",
          calendar_integration_id: integration.id,
          event_count: count
        )

        :ok

      {:error, changeset} ->
        Logger.warning("Failed to persist Exchange sync state",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )

        :ok
    end
  end

  defp full_read_stamp(:full, now), do: %{last_full_sync_at: now, items_unlisted_at: nil}

  defp full_read_stamp(:full_but_unlisted, now),
    do: %{last_full_sync_at: now, items_unlisted_at: now}

  defp full_read_stamp(:incremental, _now), do: %{}
end
