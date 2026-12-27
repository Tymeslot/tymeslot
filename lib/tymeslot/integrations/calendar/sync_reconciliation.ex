defmodule Tymeslot.Integrations.Calendar.SyncReconciliation do
  @moduledoc """
  Meeting-level reconciliation of external calendar changes.

  Every sync worker (Google, CalDAV, Outlook, etc.) reaches this module
  through `Tymeslot.Integrations.Calendar.Sync`, once its cache write has
  committed: `post_commit_reconciliation/2` for created and updated events,
  `reconcile_deletions/3` for deleted ones. Both are provider-agnostic and
  look up linked Tymeslot meetings by every identifier an event carries.

  The meeting-side consequences of a detected change (sync-status updates,
  auto-cancellation, host notifications) belong to the Meetings context and
  are delegated to `Tymeslot.Meetings.ExternalCalendar.apply_external_calendar_change/5`.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Calendar.TimingChange
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Profiles

  @typep integration_id :: integer()
  @typep signal :: :deleted | :modified

  @typedoc """
  Identifies an externally deleted provider event by `:provider_event_id`
  and/or `:uid` — whichever identifiers the provider's deletion signal
  carries. At least one should be non-nil for the deletion to have effect.
  """
  @type deletion_ref :: %{
          optional(:provider_event_id) => String.t() | nil,
          optional(:uid) => String.t() | nil
        }

  @doc """
  Side effects that must run after the cache upsert transaction commits:
  invalidating the availability cache, the PubSub broadcast, and the
  linked-meeting time-change reconciliation.

  Safe to call outside any transaction. Idempotent — availability cache
  invalidation, a PubSub re-broadcast, and time-change reconciliation are
  all safe to repeat.

  Every event is seen to, then `{:error, :end_change_not_followed}` is returned
  if a meeting could not be given the end its event shows, which the meetings
  context has logged. A provider reports a change once, so a sync that keeps a
  cursor must not advance it then: the end is followed when the event is read
  again.
  """
  @spec post_commit_reconciliation(CalendarIntegrationSchema.t(), [CalendarEvent.t()]) ::
          :ok | {:error, :end_change_not_followed}
  def post_commit_reconciliation(_integration, []), do: :ok

  def post_commit_reconciliation(%CalendarIntegrationSchema{} = integration, calendar_events)
      when is_list(calendar_events) do
    each_linked_meeting(
      integration,
      calendar_events,
      &reconcile_time_change(integration, &1, &2, &3)
    )
  end

  @doc """
  The side effects of `post_commit_reconciliation/2` for `calendar_events`,
  the first read of a calendar, but for the reconciliation: what each event
  shows is taken as the starting point of the meeting linked to it
  (`ExternalCalendar.accept_calendar_timing/4`), so a later sync measures
  the meeting against it, and nothing about the meeting changes. What it
  would find changed may have changed long ago, while nothing read the
  calendar, and acting on it now would move or flag bookings and tell their
  guests.
  """
  @spec accept_calendar_timing(CalendarIntegrationSchema.t(), [CalendarEvent.t()]) :: :ok
  def accept_calendar_timing(_integration, []), do: :ok

  def accept_calendar_timing(%CalendarIntegrationSchema{} = integration, calendar_events)
      when is_list(calendar_events) do
    each_linked_meeting(integration, calendar_events, &accept_timing/3)
  end

  defp each_linked_meeting(integration, calendar_events, fun) do
    # Invalidate any cached availability for this user first, so subscribers
    # reacting to the PubSub broadcast below recompute against fresh events
    # instead of returning stale pre-sync slots.
    Sync.invalidate_cache_for_user(integration)

    uids = Enum.map(calendar_events, & &1.uid)
    SyncBroadcast.broadcast_cache_update(integration.user_id, uids)

    # Match on every identifier the events carry, not `provider_event_id`
    # alone: a CalDAV event holds its href there while the meeting it mirrors
    # is only reachable by UID, so an id-only join found no meeting for any
    # CalDAV integration and silently never reconciled a time change.
    identifiers =
      calendar_events
      |> ExternalCalendar.calendar_identifier_set()
      |> MapSet.to_list()

    meetings_by_identifier =
      ExternalCalendar.list_meetings_by_calendar_identifiers(integration.id, identifiers)

    # Read once for the batch, and only when an all-day event needs it.
    host_zone =
      if Enum.any?(calendar_events, & &1.all_day),
        do: Profiles.get_user_timezone(integration.user_id)

    results =
      for cal_event <- calendar_events,
          meeting <- List.wrap(booking_meeting(cal_event, meetings_by_identifier)) do
        ExternalCalendar.withdraw_missing_notice(meeting, cal_event.provider_calendar_id)
        fun.(meeting, cal_event, host_zone)
      end

    Enum.find(results, :ok, &(&1 != :ok))
  end

  # A booking the host turned into a recurring series comes back as the
  # series and its moved or cancelled occurrences, all carrying the
  # booking's UID. Only the series row describes the booking itself; an
  # occurrence elsewhere in the series would flag it, and the series row
  # clear it again, on every sync.
  defp booking_meeting(%CalendarEvent{} = cal_event, _meetings_by_identifier)
       when is_binary(cal_event.recurrence_id) or is_binary(cal_event.recurring_event_id),
       do: nil

  defp booking_meeting(cal_event, meetings_by_identifier),
    do: linked_meeting(cal_event, meetings_by_identifier)

  defp reconcile_time_change(integration, meeting, cal_event, host_zone) do
    case TimingChange.classify(meeting, cal_event, host_zone) do
      :moved ->
        # A Tymeslot write to the event that finished at or after the
        # event's `synced_at` may be missing from it, so every read stamps
        # its events with when it began, not with when it was answered.
        reconcile(integration.id, cal_event.provider_event_id, cal_event.uid, :modified,
          snapshot_at: cal_event.synced_at
        )

        :ok

      {:end_moved, end_time} ->
        with {:error, _logged} <- ExternalCalendar.apply_external_end_change(meeting, end_time),
             do: {:error, :end_change_not_followed}

      # The timing the calendar showed at its first read, accepted then.
      :accepted ->
        :ok

      :none ->
        # Agreement is a signal too. This pass cannot know whether an earlier
        # one flagged the meeting, and nothing else retires the flag, so a
        # divergence that has since resolved would otherwise leave the host
        # with a badge and a notification that was never withdrawn.
        ExternalCalendar.resolve_external_calendar_change(meeting)

        # In step, or a difference already accepted: what the calendar
        # shows now is what a later end change is measured against. Not
        # recorded when the end moved, since a followed end records itself
        # and one that was refused must be seen as moved again next pass.
        ExternalCalendar.record_seen_calendar_end(meeting, TimingChange.seen_end(cal_event))
    end
  end

  defp accept_timing(meeting, cal_event, host_zone) do
    case TimingChange.classify(meeting, cal_event, host_zone) do
      :moved ->
        ExternalCalendar.accept_calendar_timing(
          meeting,
          TimingChange.accepted_start(cal_event),
          TimingChange.seen_end(cal_event),
          cal_event.synced_at
        )

      {:end_moved, end_time} ->
        ExternalCalendar.accept_calendar_timing(meeting, nil, end_time, cal_event.synced_at)

      _in_step_or_accepted ->
        :ok
    end
  end

  # Accepts anything carrying the two identity fields: a `CalendarEvent` from
  # the upsert path, a `deletion_ref()` from the deletion path.
  defp linked_meeting(record, meetings_by_identifier) when is_map(record) do
    record
    |> ExternalCalendar.calendar_event_identifiers()
    |> Enum.find_value(&Map.get(meetings_by_identifier, &1))
  end

  @doc """
  Removes externally deleted provider events from the local cache and
  reconciles any linked Tymeslot meetings.

  This is the deletion-side counterpart of `Tymeslot.Integrations.Calendar.Sync.persist_normalised_events/2` —
  the single primitive all sync workers use when a provider reports deleted
  events. For each ref:

  1. The cache rows are deleted, each ref by its `:uid` when it has one,
     falling back to `:provider_event_id`. Pass `delete_cache: false` when
     the cache rows were already deleted inside an enclosing
     `Repo.transaction` (e.g. the CalDAV atomic reconciler) and only the
     post-commit reconciliation side effects remain.
  2. The linked meeting (if any) is reconciled with `:deleted`. Reconcile
     failures are logged as warnings and do not abort the remaining refs. A
     cancellation that failed is tried again by a job of its own, as a
     provider may never report the deletion again
     (`Tymeslot.Meetings.ExternalDeletion`).

  A caller that looked the events up first passes `asked_about:`, a map from
  the id of each meeting it asked about to the event and time it asked for
  (`CalendarEventMapping.missing_notice/1`). A meeting that has another by now
  is left alone: the answer is not about it, and a reschedule queues the write
  of its event along with the new time.

  Both steps are batched: the whole list costs two `DELETE`s and one `SELECT`
  rather than roughly three round-trips per ref, which matters because the
  common case is a cancelled event with no linked meeting paying the full
  cost to learn there is nothing to do. A backlog drain after a stuck sync
  token can be thousands of events in one job.

  Duplicate refs are collapsed, and so are two refs resolving to one meeting.
  Not for the database's sake (a batched `DELETE … WHERE uid IN (…)` is
  indifferent to duplicates, unlike the `ON CONFLICT DO UPDATE` in
  `ProviderCalendarEventQueries.upsert_batch/1`), and not for correctness either, since
  `update_calendar_sync_status_if_changed/2` already makes a repeated signal a
  no-op. It simply saves the repeated round-trip.

  Always returns `:ok`.
  """
  @spec reconcile_deletions(CalendarIntegrationSchema.t(), [deletion_ref()], keyword()) :: :ok
  def reconcile_deletions(integration, refs, opts \\ [])

  def reconcile_deletions(_integration, [], _opts), do: :ok

  def reconcile_deletions(%CalendarIntegrationSchema{} = integration, refs, opts)
      when is_list(refs) do
    refs = Enum.uniq_by(refs, &{Map.get(&1, :provider_event_id), Map.get(&1, :uid)})

    if Keyword.get(opts, :delete_cache, true) do
      delete_cached_events(integration.id, refs)
      SeriesRules.forget_orphans(integration.id)
    end

    reconcile_deleted_meetings(integration, refs, Keyword.get(opts, :asked_about, %{}))
  end

  # Mirrors the per-ref precedence exactly: a ref carrying a uid is deleted by
  # uid and never by provider event id, and a ref carrying neither is skipped.
  # Both query helpers chunk internally, so an arbitrarily long list is safe.
  defp delete_cached_events(integration_id, refs) do
    {by_uid, rest} = Enum.split_with(refs, &is_binary(Map.get(&1, :uid)))

    by_uid
    |> Enum.map(&Map.get(&1, :uid))
    |> then(&ProviderCalendarEventQueries.delete_by_uids(integration_id, &1))

    rest
    |> Enum.map(&Map.get(&1, :provider_event_id))
    |> Enum.filter(&is_binary/1)
    |> then(&ProviderCalendarEventQueries.delete_by_provider_event_ids(integration_id, &1))

    # A deleted series master takes its occurrences with it: Google and
    # Outlook cache each occurrence under its own uid, naming the master in
    # `recurring_event_id`. CalDAV rows never carry one, so this is inert there.
    refs
    |> Enum.map(&Map.get(&1, :provider_event_id))
    |> Enum.filter(&is_binary/1)
    |> then(&ProviderCalendarEventQueries.delete_by_recurring_event_ids(integration_id, &1))

    :ok
  end

  defp reconcile_deleted_meetings(integration, refs, asked_about) do
    # A `deletion_ref()` carries the same two identifiers a meeting does, so it
    # feeds the shared identity rule (`Tymeslot.Meetings.CalendarEventLink`)
    # directly. A CalDAV booking stores no href, so a ref reaches it only by
    # its `:uid`: a caller told of a deletion by href alone has to supply the
    # uid, as `CalDAV.SyncReconciler` does from the cached rows.
    identifiers = refs |> ExternalCalendar.calendar_identifier_set() |> MapSet.to_list()

    meetings_by_identifier =
      ExternalCalendar.list_meetings_by_calendar_identifiers(integration.id, identifiers)

    refs
    |> Enum.map(&linked_meeting(&1, meetings_by_identifier))
    |> Enum.reject(&is_nil/1)
    # One meeting can be reached by two refs: its uid and its provider event
    # id arriving as separate deletions. The repeat is already harmless
    # downstream, so this only saves the second round-trip.
    |> Enum.uniq_by(& &1.id)
    |> Enum.filter(&still_asked_about?(&1, asked_about))
    |> Enum.each(&reconcile_deleted_meeting(integration, &1))

    :ok
  end

  defp still_asked_about?(%{id: meeting_id} = meeting, asked_about) do
    case asked_about do
      %{^meeting_id => notice} -> CalendarEventMapping.missing_notice(meeting) == notice
      _not_looked_up -> true
    end
  end

  defp reconcile_deleted_meeting(integration, meeting) do
    case ExternalCalendar.apply_external_calendar_change_to_meeting(meeting, :deleted) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Reconcile failed for deleted event",
          calendar_integration_id: integration.id,
          meeting_id: meeting.id,
          provider_event_id: meeting.provider_event_id,
          reason: LogFormat.reason(reason)
        )
    end
  end

  @doc """
  Main reconciliation entry point.

  Called by all sync workers when detecting changes to linked meetings.
  Delegates the meeting-side consequences to the Meetings context.

  - `integration_id` — the calendar integration ID
  - `provider_event_id` — the provider-native event ID (may be `nil` for CalDAV)
  - `uid` — the iCal UID of the event (may be `nil` for Outlook deleted events)
  - `signal` — `:deleted` or `:modified`

  `opts` are passed through (see `Tymeslot.Meetings.ExternalCalendar.apply_external_calendar_change/5`).

  Returns `:ok` when no action was needed (no linked meeting, already up-to-date)
  or when the status was successfully updated.
  """
  @spec reconcile(integration_id(), String.t() | nil, String.t() | nil, signal(), keyword()) ::
          :ok | {:error, term()}
  def reconcile(integration_id, provider_event_id, uid, signal, opts \\ []) do
    ExternalCalendar.apply_external_calendar_change(
      integration_id,
      provider_event_id,
      uid,
      signal,
      opts
    )
  end

  @doc """
  Looks up a meeting linked to a calendar event by provider event ID or UID.

  Returns `{:ok, meeting}` if a linked meeting is found, `{:error, :not_found}`
  otherwise. Tries `provider_event_id` first, falls back to `uid`.
  """
  @spec find_meeting(integration_id(), String.t() | nil, String.t() | nil) ::
          {:ok, term()} | {:error, :not_found}
  def find_meeting(integration_id, provider_event_id, uid) do
    ExternalCalendar.find_meeting_by_calendar_event(integration_id, provider_event_id, uid)
  end
end
