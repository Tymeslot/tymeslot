defmodule Tymeslot.Integrations.Calendar.CalDAV.SyncReconciler do
  @moduledoc """
  Applies what a CalDAV sync read to the cache, and to the bookings linked to
  it.

  Handles two kinds of read:

  1. **A sync-collection delta** (Tier 1, `process_tier1/4`), which names the
     removed resources by href, and brings each changed one whole. A series is
     one resource, so a cached occurrence that its changed series no longer has
     is gone with the read: its row is replaced, as the event itself stands,
     and no booking is asked about.

  2. **A full listing** (Tier 2/3, `process_full_fetch/7`), which implies a
     deletion by absence: a cached event inside the sync window that the
     listing leaves out. An event the server still lists but whose data could
     not be read, or is not valid, has not disappeared, and keeps its cached
     row.

  Either way, an event that also arrives in the same read is not missing, and
  a missing event linked to an upcoming booking is looked up in the rest of
  the account, by two syncs a while apart, before it counts as deleted
  (`CalDAV.MissingBookings`). A booked event that arrives from another
  calendar than its booking names was moved there, and the booking follows it.

  Several calendars can hold a copy of one event, which the cache keeps as one
  calendar's (`CalDAV.CalendarCopies`). An event that arrives from a calendar
  its rows do not stand for is not written, and one its own calendar has lost
  passes to another that still holds it instead of being deleted.

  ## Order of work

  The missing events are determined and looked up first, because the lookups
  are network calls and the transaction holds the integration's cache lock.

  The cache writes (upsert and delete) then run in a single
  `Repo.transaction`. A crash, exception, or error return mid-way rolls the
  whole batch back, so the cache can never observe a partial sync. An event
  whose check is outstanding keeps its row, and the rest of the batch is
  applied all the same.

  A booking is found through the cached row of its event, so the deletion of a
  booked event is recorded on the booking in that same transaction, with a job
  that cancels it should this run stop before it does.

  Meeting-level reconciliation, the cancellations and PubSub broadcasts run
  **after** the commit, because they have observable side effects (emails,
  cancellation workflows) that must not be rolled back. An event that
  only moved because it is read on another clock (`CalDAV.FloatingRereads`) is
  no change to the booking linked to it.

  ## Results

  Both functions return `:ok`, or `{:error, reason}` with nothing written.
  Two errors come with the batch applied, and tell the caller not to advance
  the sync token:

    * `:booking_checks_outstanding`: some booking's check is still to be made
      again, or some calendar to be asked again for its copy of an event.
    * `:end_change_not_followed`: some booking could not be given the end its
      event shows, and is when the event is read again.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalDAV.CalendarCopies
  alias Tymeslot.Integrations.Calendar.CalDAV.CalendarCopies.Search
  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.CalDAV.FloatingRereads
  alias Tymeslot.Integrations.Calendar.CalDAV.HostAddresses
  alias Tymeslot.Integrations.Calendar.CalDAV.MissingBookings
  alias Tymeslot.Integrations.Calendar.CalDAV.SuspiciousListingQueries
  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.LargeReads
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Profiles
  alias Tymeslot.Repo

  @doc """
  Reconciles a Tier 2/3 full-fetch response.

  Cached events in the sync window that the listing leaves out are deleted,
  unless the deletion circuit breaker refuses the batch, in which case nothing
  of it is written and the result is `{:error, :suspicious_bulk_deletion}`.
  See the moduledoc for the order of work and the results.

  Options:

    * `:unreadable_hrefs`: the hrefs of resources the server listed but whose
      data could not be read. Cached rows under one of them are left as they
      are, neither deleted nor counted by the circuit breaker.
  """
  @spec process_full_fetch(
          map(),
          list(map()),
          DateTime.t(),
          DateTime.t(),
          DateTime.t(),
          String.t(),
          keyword()
        ) :: :ok | {:error, term()}
  def process_full_fetch(
        integration,
        events,
        start_time,
        end_time,
        sync_started_at,
        calendar_path,
        opts \\ []
      ) do
    context = normalisation_context(integration, sync_started_at)

    with {:ok, calendar_events, invalid_hrefs} <-
           LargeReads.run(events, fn -> EventProcessor.normalise_listing(events, context) end) do
      reconcile_listing(
        integration,
        calendar_events,
        comparable_hrefs(invalid_hrefs ++ Keyword.get(opts, :unreadable_hrefs, [])),
        {start_time, end_time, context},
        calendar_path
      )
    end
  end

  defp reconcile_listing(integration, calendar_events, unreadable, read, calendar_path) do
    {_start_time, _end_time, context} = read
    read_cached = fn -> readable_refs(integration, unreadable, read, calendar_path) end
    cached = read_cached.()
    missing = missing(integration, cached, calendar_events)

    # A row to be handed over, or replaced, under a new uid is not a deletion.
    renamed = calendar_events |> FormerUidQueries.claims() |> MapSet.new(&elem(&1, 0))
    gone = Enum.reject(missing, &(&1.uid in renamed))

    refused_since = SuspiciousListingQueries.refused_since(integration.id, calendar_path)
    judge = &deletion_verdict(cached, &1, calendar_events, refused_since)
    {verdict, gone} = unless_moved(integration, judge.(gone), judge, gone, context)

    case verdict do
      # The next cycle re-evaluates against a fresh fetch. The worker discards
      # rather than retrying: a retry within this cycle would refuse alike.
      :refuse ->
        SuspiciousListingQueries.put_new(integration.id, calendar_path, Clock.utc_now())
        log_suspicious_deletion(integration, cached, gone, calendar_path)
        {:error, :suspicious_bulk_deletion}

      # Forgotten only once all of it is applied: a booking still to be looked
      # up again leaves the next listing as suspicious as this one.
      :proceed_after_grace ->
        log_deletions(:proceed_after_grace, integration, gone, calendar_path)

        with :ok <- apply_read(integration, calendar_events, missing, read_cached, context),
             do: SuspiciousListingQueries.delete(integration.id, calendar_path)

      verdict ->
        SuspiciousListingQueries.delete(integration.id, calendar_path)
        log_deletions(verdict, integration, gone, calendar_path)
        apply_read(integration, calendar_events, missing, read_cached, context)
    end
  end

  # The cached rows the listing speaks for. An unreadable resource has no UID, so
  # its rows are found by href, every occurrence of a series sharing the one. A
  # listing speaks for the UIDs alone: other occurrences may still stand under a
  # missing one's href.
  defp readable_refs(integration, unreadable, {start_time, end_time, context}, calendar_path) do
    for {uid, href} <-
          ProviderCalendarEventQueries.list_refs_in_range(
            integration.id,
            start_time,
            end_time,
            context.synced_at,
            calendar_path
          ),
        UrlBuilder.comparable_href(href) not in unreadable,
        do: %{uid: uid, provider_event_id: nil}
  end

  # Events another calendar of the account holds were moved there: they say
  # nothing against the listing, however large their share of it. Only a
  # calendar a booking's event is looked for in counts, or a listing that
  # failed could cancel a booking a colleague's read-only calendar has a copy of.
  defp unless_moved(integration, :refuse, judge, gone, context) do
    found = Search.run(CalendarCopies.new(integration), gone, context)
    writable = ProviderCommon.caldav_writable_paths(integration)

    gone =
      Enum.reject(gone, fn ref ->
        case found[ref.uid] do
          {:copy, path, _events} -> path in writable
          _no_copy_or_unanswered -> false
        end
      end)

    {judge.(gone), gone}
  end

  defp unless_moved(_integration, verdict, _judge, gone, _context), do: {verdict, gone}

  @doc """
  Reconciles a Tier 1 sync-collection response: the changed events, and the
  hrefs of the resources the server reports deleted. See the moduledoc for the
  order of work and the results.

  Options:

    * `:read_at`: when the server was asked, by default now. A cached row
      written since may hold a change the read predates, and is kept, and a
      booking's event written since is not compared with the booking.
  """
  @spec process_tier1(map(), list(map()), list(String.t()), keyword()) :: :ok | {:error, term()}
  def process_tier1(integration, events, deleted_hrefs, opts \\ []) do
    read_at = Keyword.get_lazy(opts, :read_at, fn -> DateTime.utc_now(:microsecond) end)
    context = normalisation_context(integration, read_at)

    with {:ok, calendar_events, invalid_hrefs} <-
           LargeReads.run(events, fn -> EventProcessor.normalise_listing(events, context) end) do
      read_cached = fn -> refs_under(integration, deleted_hrefs) end

      apply_read(
        integration,
        calendar_events,
        missing(integration, read_cached.(), calendar_events),
        read_cached,
        context,
        {whole_resources(events, invalid_hrefs), read_at}
      )
    end
  end

  # The hrefs of the changed resources whose every event was read. Taken from
  # the resources rather than from the expanded events, which hold none of a
  # series whose remaining dates all lie outside the window.
  defp whole_resources(events, invalid_hrefs) do
    unreadable = invalid_hrefs |> Enum.reject(&is_nil/1) |> comparable_hrefs()

    events
    |> Enum.reject(& &1[:partly_read])
    |> Enum.map(& &1[:href])
    |> Enum.reject(&(is_nil(&1) or UrlBuilder.comparable_href(&1) in unreadable))
  end

  # ---------------------------------------------------------------------------
  # Deletion circuit breaker
  # ---------------------------------------------------------------------------

  # A full-fetch listing implies deletions by *absence*: any cached UID the
  # server no longer returns is treated as deleted, which feeds
  # `apply_external_calendar_change(:deleted)` — auto-cancelling the linked
  # meeting and emailing both parties. That inference is only sound when the
  # listing is authoritative. A syntactically valid but empty response, or a
  # batch where every event failed to parse and was silently dropped, both
  # arrive here as "the server returned (almost) nothing" and would classify
  # the entire cache as stale — the one non-self-healing damage path in the
  # sync stack.
  #
  # A deletion batch looks suspicious when either the remote set is empty while
  # the cache is not (the strongest failed-read signal, applied at any cache
  # size), or a non-trivial cache would lose more than
  # `@bulk_delete_ratio_threshold` of its rows in a single sync.
  #
  # Suspicion alone cannot refuse forever, though. A failed read and a calendar
  # the user genuinely emptied produce the *same* listing, so "wait for a later
  # healthy fetch" never resolves the second case: the refusal blocks the sync
  # token, the next cycle re-fetches the same empty listing, and the integration
  # deadlocks. What separates the two is persistence over time — a transient
  # read failure does not survive dozens of cycles.
  #
  # So: refuse a suspicious batch for `@bulk_delete_grace_hours` from the first
  # refusal (`SuspiciousListingQueries`), after which the absence is treated as
  # real and the deletions are reconciled. A read of the calendar that is not
  # suspicious in between ends the wait, and the next refusal starts another.
  # Ordinary small deletions stay below the threshold and are never delayed.
  #
  # The wait cannot be read off the cached rows. `synced_at` only says when a
  # fetch last returned the event, and on Tiers 1 and 2 an unchanged event is
  # returned by the daily full fetch alone, so it is a day old before anything
  # has gone missing. `missing_since` counts the wait of `MissingBookings`,
  # which starts once the batch is let through.
  @bulk_delete_ratio_threshold 0.8
  @bulk_delete_min_cache 5
  @bulk_delete_grace_hours 24

  # Classifies a deletion batch. `:proceed_after_grace` is `:proceed` that the
  # circuit breaker held back until the absence was corroborated over time; it
  # is distinguished only so the release can be logged.
  @spec deletion_verdict(
          [MissingBookings.ref()],
          [MissingBookings.ref()],
          [CalendarEvent.t()],
          DateTime.t() | nil
        ) :: :nothing_to_delete | :proceed | :proceed_after_grace | :refuse
  defp deletion_verdict(cached, missing, calendar_events, refused_since) do
    cond do
      missing == [] -> :nothing_to_delete
      not suspicious_deletion?(cached, missing, calendar_events) -> :proceed
      grace_over?(refused_since) -> :proceed_after_grace
      true -> :refuse
    end
  end

  # Nothing fetched over a populated cache, or too large a share of it missing.
  defp suspicious_deletion?(_cached, _missing, []), do: true

  defp suspicious_deletion?(cached, missing, _calendar_events),
    do: over_delete_ratio?(length(cached), length(missing))

  defp over_delete_ratio?(cached_count, missing_count)
       when cached_count >= @bulk_delete_min_cache,
       do: missing_count / cached_count >= @bulk_delete_ratio_threshold

  defp over_delete_ratio?(_cached_count, _missing_count), do: false

  defp grace_over?(nil), do: false

  defp grace_over?(refused_since) do
    cutoff = DateTime.add(Clock.utc_now(), -@bulk_delete_grace_hours, :hour)
    not DateTime.after?(refused_since, cutoff)
  end

  # Logged at :warning, not :error — the refusal is expected, self-resolving,
  # and needs no operator action, so it must not read as a page.
  defp log_suspicious_deletion(integration, cached, missing, calendar_path) do
    Logger.warning(
      "CalDAV full fetch would delete a suspicious share of the cache; refusing to reconcile deletions",
      calendar_integration_id: integration.id,
      calendar_path: calendar_path,
      cached_count: length(cached),
      missing_count: length(missing),
      grace_hours: @bulk_delete_grace_hours
    )
  end

  # A release is worth an operator-visible line at :warning: real cancellations
  # and participant emails follow from it, after a batch that looked suspicious.
  # An ordinary deletion is routine and stays at :info.
  defp log_deletions(:nothing_to_delete, _integration, _missing, _calendar_path), do: :ok

  defp log_deletions(:proceed_after_grace, integration, missing, calendar_path) do
    Logger.warning(
      "CalDAV deletion circuit breaker released after grace period; reconciling deletions",
      calendar_integration_id: integration.id,
      calendar_path: calendar_path,
      missing_count: length(missing),
      grace_hours: @bulk_delete_grace_hours
    )
  end

  defp log_deletions(:proceed, integration, missing, _calendar_path) do
    Logger.info("CalDAV full fetch detected missing events",
      calendar_integration_id: integration.id,
      missing_count: length(missing)
    )
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # `read_at` is when the server was asked: what Tymeslot has written to an
  # event since is not in the read (`SyncReconciliation`).
  defp normalisation_context(integration, read_at) do
    calendar_paths = integration.calendar_paths || []

    %{
      calendar_integration_id: integration.id,
      # Only the fallback for an event whose href matches no known collection.
      # The normaliser files each event under the path its own href is rooted
      # at, so a batch spanning several calendars is filed per calendar rather
      # than all under the first one.
      provider_calendar_id: List.first(calendar_paths),
      calendar_paths: calendar_paths,
      host_addresses: HostAddresses.for_integration(integration),
      owner_timezone: Profiles.get_user_timezone(integration.user_id),
      synced_at: read_at
    }
  end

  # First in each atomic transaction, before any cached row is read or
  # written: the integration cache lock, in the order
  # `IntegrationCacheQueries` documents, so a deletion of the integration or
  # its account cannot deadlock against this transaction.
  defp lock_cache!(integration) do
    case IntegrationCacheQueries.lock(integration.id) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # The cached rows under any of `hrefs`, by their uid and href. Rows and
  # server may spell one href differently, so the comparison is made here.
  defp refs_under(_integration, []), do: []

  defp refs_under(integration, hrefs) do
    hrefs = comparable_hrefs(hrefs)

    for {uid, href} <- ProviderCalendarEventQueries.list_refs(integration.id),
        UrlBuilder.comparable_href(href) in hrefs,
        do: %{uid: uid, provider_event_id: href}
  end

  defp comparable_hrefs(hrefs), do: MapSet.new(hrefs, &UrlBuilder.comparable_href/1)

  # The cached refs whose event does not arrive in the same read, each naming
  # its series when that is missing whole.
  #
  # A client may delete a resource and recreate it under another name, and a
  # delta then holds both. A row under a series' bare UID whose occurrences
  # came back is not missing either: the server only ever returns the
  # occurrences. A synced stand-in goes in `Sync.upsert_cache/2`; one that
  # stays holds a queued edit or delete and waits for the queue. Pruning it
  # would lose that change and could cancel a booking linked to it by its UID.
  defp missing(integration, cached, calendar_events) do
    arrived =
      calendar_events
      |> MapSet.new(fn %CalendarEvent{uid: uid} -> uid end)
      |> MapSet.union(Sync.series_uids(calendar_events))

    missing = Enum.reject(cached, &(&1.uid in arrived))
    MissingBookings.with_series(integration, missing, calendar_events)
  end

  defp uids(refs), do: Enum.map(refs, & &1.uid)

  # Deletes the rows of the resources `hrefs` whose events those no longer hold.
  # Only within the window, since an occurrence outside it is never read.
  defp delete_dropped(_integration, _calendar_events, {[], _read_at}), do: []

  defp delete_dropped(integration, calendar_events, {hrefs, read_at}) do
    hrefs = comparable_hrefs(hrefs)
    arrived = MapSet.new(calendar_events, & &1.uid)

    dropped =
      for {uid, href} <-
            ProviderCalendarResourceQueries.list_refs_in_window(integration.id, Sync.window()),
          uid not in arrived and UrlBuilder.comparable_href(href) in hrefs,
          do: uid

    ProviderCalendarSweepQueries.delete_unwritten(integration.id, dropped, read_at)
  end

  # Looks up the bookings among `missing`, and the copies other calendars hold
  # of the events nothing more is to be learnt about, then writes the cache in
  # one transaction, then acts on the bookings.
  defp apply_read(
         integration,
         calendar_events,
         missing,
         read_cached,
         context,
         changed \\ {[], nil}
       ) do
    answers = MissingBookings.look_up(integration, missing)
    copies = CalendarCopies.new(integration)
    unsettled = MissingBookings.outstanding(integration, missing, answers)
    found = Search.run(copies, missing -- unsettled, context)

    txn_result =
      Repo.transaction(fn ->
        lock_cache!(integration)
        {outstanding, settled} = split_outstanding(integration, missing, read_cached, answers)
        written = write_arrived!(copies, calendar_events)

        # A booking before the cached row of its event, the order in which
        # moving it takes the two (`Bookings.CalendarJobs.schedule_move/1`).
        gone = MissingBookings.record_settled(integration, settled, answers)
        outstanding = outstanding ++ take_away!(copies, settled, found)

        ProviderCalendarEventQueries.mark_missing(
          integration.id,
          uids(outstanding),
          Clock.utc_now()
        )

        dropped = delete_dropped(integration, calendar_events, changed)
        {written, outstanding, settled, gone, settled != [] or dropped != []}
      end)

    with {:ok, {written, outstanding, settled, gone, rows_taken?}} <- txn_result do
      followed = announce(integration, written, rows_taken?)
      MissingBookings.settle(integration, settled, answers, gone)
      arrivals_followed = follow_arrivals(copies, calendar_events, written)

      with :ok <- report_outstanding(integration, outstanding),
           :ok <- followed,
           do: arrivals_followed
    end
  end

  # Caches those of `calendar_events` whose rows their calendar stands for, and
  # answers them, with those among them that only moved by being read on another
  # clock.
  defp write_arrived!(copies, calendar_events) do
    standing = CalendarCopies.standing(copies, calendar_events)
    reread = FloatingRereads.among(copies.integration.id, standing)

    case CalendarCopies.write(copies, standing) do
      :ok -> {standing, reread}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # Takes from the calendar just read the rows `refs`, whose events it has lost
  # and no booking needs: they pass to a copy another calendar holds, or go.
  # Answers those another calendar has yet to be asked about again, which stay.
  defp take_away!(copies, refs, found) do
    {kept, taken} = Enum.split_with(refs, &(found[&1.uid] == :unanswered))

    for {copy, uids} <- Enum.group_by(taken, &found[&1.uid], & &1.uid) do
      with {:error, reason} <- CalendarCopies.replace(copies, uids, copy),
           do: Repo.rollback(reason)
    end

    kept
  end

  defp announce(integration, {standing, reread}, rows_taken?) do
    # Taken as they stand first, so the reconciliation finds no change in them.
    Sync.accept_calendar_timing(integration, reread)
    followed = Sync.post_commit_reconciliation(integration, standing)

    # post_commit_reconciliation is a no-op when no event was written. Ensure
    # the cache is invalidated even when the sync only took rows away.
    if standing == [] and rows_taken?, do: Sync.invalidate_cache_for_user(integration)
    followed
  end

  # A booking's event is its own calendar's to show, so one that arrives from
  # another is passed over, until that calendar turns out to have lost it and
  # the booking follows the event. It is then written after all.
  defp follow_arrivals(copies, calendar_events, {standing, _reread}) do
    integration = copies.integration

    if MissingBookings.follow_arrivals(integration, calendar_events) != [] do
      written = MapSet.new(standing, & &1.uid)
      passed_over = Enum.reject(calendar_events, &(&1.uid in written))

      txn_result =
        Repo.transaction(fn ->
          lock_cache!(integration)
          write_arrived!(copies, passed_over)
        end)

      with {:ok, taken} <- txn_result, do: announce(integration, taken, false)
    else
      :ok
    end
  end

  # The lookups took time, so the rows are read again under the lock. One no
  # longer among them was written meanwhile, and one that turned up since is
  # left to a later sync, as nothing has been looked up for it.
  defp split_outstanding(_integration, [], _read_cached, _answers), do: {[], []}

  defp split_outstanding(integration, missing, read_cached, answers) do
    cached_uids = MapSet.new(read_cached.(), & &1.uid)
    still_missing = Enum.filter(missing, &(&1.uid in cached_uids))
    outstanding = MissingBookings.outstanding(integration, still_missing, answers)

    {outstanding, still_missing -- outstanding}
  end

  defp report_outstanding(_integration, []), do: :ok

  defp report_outstanding(integration, outstanding) do
    Logger.info("CalDAV sync left missing events to be checked by the next one",
      calendar_integration_id: integration.id,
      outstanding_count: length(outstanding)
    )

    {:error, :booking_checks_outstanding}
  end
end
