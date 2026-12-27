defmodule Tymeslot.CalendarGrid.EventEdit do
  @moduledoc """
  Editing an existing calendar-grid event: one change applied to the whole
  event, pushed to the provider, then written back to the cache.

  ## Why the whole event is sent

  Provider updates are full replaces, so a rename that sent only the title
  would strip the event's attendees, reminders, repeat rule and colour. The
  payload is therefore always built by `Tymeslot.CalendarGrid.ProviderPayload`
  from the complete event after the change is applied, never from the change
  alone. `changes` speaks the cache's vocabulary; that module is the one place
  it is translated into the adapters'.

  That keeps everything the cache models, which is not everything the event
  has: an event authored elsewhere carries properties Tymeslot never reads.
  For the CalDAV family the payload therefore travels with the cached
  `raw_ical` and its ETag, and the adapter patches that document property by
  property instead of rebuilding it, so an `ATTENDEE` block with its
  `PARTSTAT`, categories and `X-` properties survive an edit. Google and
  Outlook have no equivalent: their updates replace the event with the
  payload, and what the cache does not model is still lost there.

  Attendees are the one exception to "always the whole event". Outlook's
  update is a `PATCH` and a patched CalDAV document keeps what the payload
  leaves out, so on those writes the guest list is sent only by an edit that
  changes it: a Graph `PATCH` that carries attendees resets every reply, and
  a CalDAV write that carries them states the new complete list. Reminders
  are the other, on a patched CalDAV document only: the sync does not read
  its alarms, so the cached list is empty and would delete them all.
  Exchange is sent nothing but the fields the edit changed, since its sync
  does not read an item's notes (`Tymeslot.CalendarGrid.ExchangeItem`).

  ## Recurring events

  An edit of a member of a series applies to a
  `Tymeslot.CalendarGrid.RecurrenceScope`: this event, this and following, or
  all of them. `update_event/4` hands such an edit to
  `Tymeslot.CalendarGrid.SeriesEdit`, which decides per provider family what
  each scope writes, and which scopes are refused. Whichever it picks ends in
  `write_edit/6`, the same write a one-off event takes. Google and Outlook
  address an occurrence by its own id, so an edit of that one occurrence is
  written like any other event; an edit of all of them is addressed to the
  series' master, which the provider patches with only what changed.

  ### The CalDAV family

  A CalDAV series lives in one resource: the master VEVENT carrying the
  `RRULE`, plus a VEVENT per occurrence that has been edited on its own. The
  sync never stores that master — it expands it into one cached row per
  occurrence, all sharing the series' href — and
  `ICalBuilder.Patcher.patch/2` applies the payload to the master and skips
  every `RECURRENCE-ID` override. The ordinary write would therefore land on
  the whole series, and since the payload always carries the occurrence's
  own `DTSTART`, even a rename would move the series onto that occurrence.

  So an edit of one CalDAV occurrence does not take that write. `SeriesEdit`
  hands `write_edit/8` an address that turns the payload into an override of
  the occurrence (see `Calendar.Events.update_event/3`), and the provider
  answers with the document the series now lives in, which every cached row
  of the resource is given (see `ProviderCalendarResourceQueries`). An edit
  of all of them is addressed the same way and written to the series'
  master, and an edit of it and every following one to a split of the
  series; `SeriesEdit` then drops the series' rows and has the sync bring
  them back.

  ## Failure

  A failed provider write is queued for replay under the rule stated in
  `Tymeslot.CalendarGrid.EventCreation`. A queued edit is also written to
  the cache, so the grid keeps showing what the organiser saved. An edit of a
  series member is never queued (see `Tymeslot.CalendarGrid.SeriesEdit`).
  """

  alias Tymeslot.Availability
  alias Tymeslot.CalendarGrid.AllDay
  alias Tymeslot.CalendarGrid.EditGuard
  alias Tymeslot.CalendarGrid.EventVideoRooms
  alias Tymeslot.CalendarGrid.ExchangeItem
  alias Tymeslot.CalendarGrid.ProviderPayload
  alias Tymeslot.CalendarGrid.RecurrenceScope
  alias Tymeslot.CalendarGrid.SeriesEdit
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.Recurrence.Series

  require Logger

  @editable_fields ~w(summary description location start_at end_at all_day start_date end_date reminders recurrence_rule colour attendees transparency)a

  # Whether the event blocks the organiser's time, in the cache's vocabulary.
  @transparencies ~w(opaque transparent)

  @typedoc "An allowlisted map of cache fields to their new values."
  @type changes :: %{optional(atom()) => term()}

  @type failure :: %{reason: term(), retry: :queued | :not_queued}

  @typedoc "Whether a failed provider write may be queued for offline replay."
  @type retry_policy :: :queue_recoverable | :never_queue

  @doc """
  The cache fields an edit may change: the keys `changes` may carry.
  """
  @spec editable_fields() :: [atom()]
  def editable_fields, do: @editable_fields

  @doc """
  Applies `changes` to `event`, writes the whole updated event to the
  provider, and records the edit on the cached row.

  `changes` may only carry #{Enum.map_join(@editable_fields, ", ", &"`#{&1}`")};
  any other key raises `ArgumentError`, as does a `transparency` other than
  `"opaque"` (busy) or `"transparent"` (free). An event the organiser may
  not change is refused before anything is written, with the reason
  `EditGuard.write_gates/3` gives: one not on a writable calendar of theirs,
  one held by live seats, or the copy of a booking when the change is one of
  timing. A change of `transparency` to
  a booking or a booking's calendar copy is refused with `:booking` before
  anything is written (`EditGuard.free_busy_change/1`). Timing follows the
  event's resulting `all_day` flag: an all-day event keeps its dates and
  drops its timestamps, a timed event the reverse. A change that flips `all_day` also refits the `UNTIL` of
  a recurring event's rule to the value type its new `DTSTART` calls for.

  ## Options

    * `:recurrence_scope` - which occurrences of a recurring series the edit
      applies to, a `t:Tymeslot.CalendarGrid.RecurrenceScope.t/0`; defaults to
      `:this_only`, and is ignored for an event outside a series, but for
      a change of `recurrence_rule` in `:following`: the event was a member
      of a series when that scope was chosen, and the change is refused
      with `:ends_before` (see `SeriesEdit.following_rule/3`). Anything
      else raises `ArgumentError`: a scope arriving from a form is parsed with
      `RecurrenceScope.parse/1` first. See `Tymeslot.CalendarGrid.SeriesEdit`.
    * `:conference_data` - a change to a Google event's own conference, sent
      with the write: a `createRequest` from
      `Tymeslot.Integrations.Calendar.Google.ConferenceData.create_request/0`,
      or `ConferenceData.remove/0`. Without it the event's conference is left
      as it is.
    * `:notes_read` - whether a changed `description` was built from the notes
      the event has on its server. Without it, a change that would replace
      notes the cache does not hold (Exchange) is refused with
      `:notes_not_synced` (see `ExchangeItem.ensure_notes_kept/4`).
    * `:timezone` - the organiser's timezone. A timed event's `UNTIL` is an
      instant (RFC 5545 §3.3.10), so refitting one has to end the organiser's
      chosen day in their own zone; without it the day ends in UTC and the
      series gains or loses its last occurrence.
    * `:until_timezone` - the zone a new rule's `UNTIL` ended its day in, in
      which the Google and Outlook series writers read the end date back
      (see `Tymeslot.CalendarGrid.SeriesEdit`).

  Returns `{:ok, updated_event}`, or `{:error, %{reason: reason, retry:
  :queued | :not_queued}}` where `:queued` means the edit is saved locally
  and will be replayed on the next sync. An edit of a series member is never
  queued, and a scope its provider cannot write is refused with
  `:unsupported_scope` before anything is written (see
  `Tymeslot.CalendarGrid.SeriesEdit`).
  """
  @spec update_event(pos_integer(), map(), changes(), keyword()) ::
          {:ok, map()} | {:error, failure()}
  def update_event(user_id, event, changes, opts \\ []) when is_map(changes) do
    ensure_known_fields!(changes)
    scope = recurrence_scope!(opts)

    with :ok <- write_gates(user_id, event, changes),
         :ok <- free_busy_change(event, changes) do
      # The cache row, read once and used throughout: it is what says whether
      # the event belongs to a series, since the caller's copy may be an
      # optimistic one built from a form, and it carries the document the
      # CalDAV adapters patch.
      stored = stored_row(event)

      case Occurrence.series_family(stored || event) do
        :single -> update_single(user_id, event, stored, scope, changes, opts)
        family -> SeriesEdit.update_event(user_id, event, stored, family, scope, changes, opts)
      end
    end
  end

  defp write_gates(user_id, event, changes) do
    kind = if EditGuard.timing_change?(changes), do: :timing, else: :change

    case EditGuard.write_gates(user_id, event, kind) do
      :ok -> :ok
      {:error, reason} -> {:error, %{reason: reason, retry: :not_queued}}
    end
  end

  # A booking and a booking's calendar copy follow their meeting type's
  # "show as free" setting, whatever the caller offered.
  defp free_busy_change(event, %{transparency: _transparency}) do
    case EditGuard.free_busy_change(event) do
      :ok -> :ok
      {:error, reason} -> {:error, %{reason: reason, retry: :not_queued}}
    end
  end

  defp free_busy_change(_event, _changes), do: :ok

  # A change of repeat rule for this and the following events was chosen
  # for a member of a series, with a `COUNT` given for the whole series. A
  # sync since may have made the cached event a one-off, and writing the
  # rule to it would start a new series of the whole count from here, so it
  # is refused as a series with nothing left of it from this event on.
  defp update_single(_user_id, _event, _stored, :following, %{recurrence_rule: _rule}, _opts),
    do: {:error, %{reason: :ends_before, retry: :not_queued}}

  defp update_single(user_id, event, stored, _scope, changes, opts) do
    with {:ok, updated} <- write_edit(user_id, event, stored, changes, opts, :queue_recoverable) do
      sync_new_series(updated, changes)
      {:ok, updated}
    end
  end

  # An event given a repeat rule is cached as one row for the whole series
  # until a sync brings its occurrences, which are previewed meanwhile
  # (`Tymeslot.Integrations.Calendar.SeriesPreview`), so the sync is asked
  # for at once.
  defp sync_new_series(updated, %{recurrence_rule: rule}) when is_binary(rule) and rule != "",
    do:
      SeriesEdit.request_sync_unless_backing_off(
        Map.get(updated, :provider),
        updated.calendar_integration_id
      )

  defp sync_new_series(_updated, _changes), do: :ok

  @doc """
  How `event` may be edited from the grid: `{:ok, :single}` for an event
  outside any series, `{:ok, :series}` for a member of one whose edit takes a
  scope, and `{:ok, :this_only}` for a member of a series whose provider has
  no scoped edit (Exchange), which is written to that event alone. Reads the
  cached row, as `update_event/4` does. See `Tymeslot.CalendarGrid.SeriesEdit`.
  """
  @spec edit_scopes(map()) :: {:ok, :single | :this_only | :series}
  def edit_scopes(event) do
    (stored_row(event) || event)
    |> Occurrence.series_family()
    |> SeriesEdit.edit_scopes()
  end

  @doc """
  Saves an edit of `event` for replay on the next sync without writing it
  now, as a failed write a retry can recover would be (see "Failure" in the
  moduledoc), and records it on the cached row. For an edit that can no
  longer be made in time, such as one still queued in the grid when the node
  stops (see `Tymeslot.CalendarGrid.WriteGuardian`).

  Answers `{:ok, updated_event}` once it is queued, or `{:error,
  :not_queued}` for an event whose integration has no offline queue, a
  member of a series or an event the change makes one (never queued), or a
  change that cannot be applied.
  """
  @spec queue_for_retry(pos_integer(), map(), changes(), keyword()) ::
          {:ok, map()} | {:error, :not_queued}
  def queue_for_retry(user_id, event, changes, opts \\ []) when is_map(changes) do
    ensure_known_fields!(changes)
    stored = stored_row(event)

    with :single <- Occurrence.series_family(stored || event),
         {:ok, updated} <- apply_changes(event, changes, opts),
         {:ok, payload} <- ProviderPayload.from_event(updated),
         payload =
           payload
           |> ProviderPayload.put_show_as(stored, changes)
           |> put_stored_document(stored)
           |> scope_merged_fields(event, changes),
         :queued <- queue_retry(:queue_recoverable, user_id, updated, payload, :not_written) do
      {:ok, updated}
    else
      _not_queued -> {:error, :not_queued}
    end
  end

  @typedoc """
  Turns the payload of a whole event into the write the provider is given,
  or refuses it before anything is written.
  """
  @type address :: (map() -> {:ok, map()} | {:error, term()})

  @typedoc """
  Given what the provider answered a successful write: `:ok`, or
  `{:ok, answer}` with the document a rewritten resource now holds, or the
  series a split made for the following occurrences (`:tail`).
  """
  @type answered :: (:ok | {:ok, map()} -> map())

  @doc """
  The write every edit ends in, once it is known which event it lands on:
  applies `changes` to `event`, writes the whole updated event to the
  provider, and records the edit on the cached row `stored`.

  `retry` says what a failed write does: `:queue_recoverable` queues one a
  retry can recover (see the moduledoc), `:never_queue` reports every failure
  as `:not_queued`. `address` gets the last word on the payload; by default
  it is written as built. A provider that rewrote a resource the event shares
  with others answers with its new document, and every cached row of the
  resource is given it. `answered` is handed the provider's answer once the
  write succeeded, and answers what the returned event has besides the edit;
  by default nothing.

  Called by `update_event/4` and by `Tymeslot.CalendarGrid.SeriesEdit`;
  everything else goes through `update_event/4`.
  """
  @spec write_edit(
          pos_integer(),
          map(),
          map() | nil,
          changes(),
          keyword(),
          retry_policy(),
          address(),
          answered()
        ) :: {:ok, map()} | {:error, failure()}
  def write_edit(
        user_id,
        event,
        stored,
        changes,
        opts,
        retry,
        address \\ &{:ok, &1},
        answered \\ fn _answer -> %{} end
      ) do
    with :ok <- ExchangeItem.ensure_notes_kept(user_id, stored || event, changes, opts),
         {:ok, updated} <- apply_changes(event, changes, opts),
         {:ok, payload} <- ProviderPayload.from_event(updated),
         {:ok, payload} <-
           payload
           |> maybe_put_conference(Keyword.get(opts, :conference_data))
           |> ProviderPayload.put_series_zone(Keyword.get(opts, :timezone))
           |> ProviderPayload.put_show_as(stored, changes)
           |> put_stored_document(stored)
           |> scope_merged_fields(event, changes)
           |> ExchangeItem.put_changed_fields(event, changes)
           |> address.() do
      if awaiting_create?(stored, updated, retry),
        do: join_waiting_create(user_id, stored, updated, payload),
        else: write_to_provider(user_id, event, updated, payload, retry, answered)
    else
      {:error, reason} -> {:error, %{reason: reason, retry: :not_queued}}
    end
  end

  # An event whose create is still queued is on no server yet, so an update
  # could only be answered with "not found". One the edit makes a series
  # cannot be queued (`queue_retry/5`), and is left to that answer.
  defp awaiting_create?(%{sync_state: "locally_created"}, updated, :queue_recoverable),
    do: not Series.member?(updated)

  defp awaiting_create?(_stored, _updated, _retry), do: false

  # The queued create takes the edit along, and a sync is asked for to send it.
  defp join_waiting_create(user_id, stored, updated, payload) do
    retry = queue_retry(:queue_recoverable, user_id, updated, payload, :awaiting_create)

    if retry == :queued,
      do:
        SeriesEdit.request_sync_unless_backing_off(
          stored.provider,
          stored.calendar_integration_id
        )

    {:error, %{reason: :awaiting_create, retry: retry}}
  end

  defp recurrence_scope!(opts) do
    scope = Keyword.get(opts, :recurrence_scope, :this_only)

    if scope in RecurrenceScope.values() do
      scope
    else
      raise ArgumentError,
            "expected :recurrence_scope to be one of #{inspect(RecurrenceScope.values())}, " <>
              "got: #{inspect(scope)}"
    end
  end

  defp stored_row(event) do
    case ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid) do
      {:ok, row} -> row
      {:error, :not_found} -> nil
    end
  end

  # The document the provider last gave us, for the adapters that can patch it
  # rather than rebuild the event from the payload. It is read from the cache
  # row rather than taken off `event`, which is whatever the grid last
  # assigned and may be an optimistic copy built from a form: a payload that
  # quietly arrived without a document would be rebuilt, which is the loss
  # this exists to prevent.
  #
  # The row also says whose event it is, which decides whether the write
  # marks it as Tymeslot's, and holds the raw Google event, whose unmodelled
  # fields a Google `PUT` has to restate.
  defp put_stored_document(payload, nil), do: payload

  defp put_stored_document(payload, row) do
    payload
    |> Map.merge(%{
      created_by_tymeslot: row.created_by_tymeslot,
      provider_metadata: row.provider_metadata
    })
    |> put_raw_ical(row)
  end

  defp put_raw_ical(payload, %{raw_ical: raw_ical} = row)
       when is_binary(raw_ical) and raw_ical != "",
       do: Map.merge(payload, %{raw_ical: raw_ical, etag: row.etag})

  defp put_raw_ical(payload, _no_document), do: payload

  # Google's `events.update` is a `PUT`, so its payload has to carry the guest
  # list on every write or the guests are deleted. Outlook's `PATCH` and a
  # patched CalDAV document are merges instead: a key the payload leaves out
  # keeps its value on the server. There, sending the list with an edit that
  # is not about attendees can only do harm. Graph replaces the collection,
  # and every reply with it, and a stale or empty cached list would take the
  # guests off the event. So those writes carry attendees only when the edit
  # changes them. A CalDAV event with no stored document is rebuilt from the
  # payload, not patched, and keeps the whole list.
  defp scope_merged_fields(payload, event, changes) do
    payload
    |> scope_attendees(event, changes)
    |> scope_reminders(event, changes)
  end

  defp scope_attendees(payload, _event, %{attendees: _attendees}), do: payload

  defp scope_attendees(payload, event, _changes) do
    if merges_attendees?(Map.get(event, :provider), payload),
      do: Map.delete(payload, :attendees),
      else: payload
  end

  defp merges_attendees?(provider, _payload) when provider in [:outlook, "outlook"], do: true
  defp merges_attendees?(provider, payload), do: patches_document?(provider, payload)

  # The patcher removes the alarms a reminder can express that the payload's
  # `:reminders` leaves out, and a row cached before the sync read alarms
  # holds no reminders at all, so sending them with an edit that is not
  # about reminders could delete the reminders on the organiser's server. A
  # patched document keeps the alarms a payload leaves out, so those writes
  # carry reminders only when the edit changes them. Google and Outlook read
  # their reminders back on sync and treat a missing key as a reset (Google's
  # calendar defaults, Outlook's reminder switched off), so they keep it.
  # Google reads an empty list as "the calendar's defaults" (see
  # `Google.EventMapper`), so taking every reminder off is said explicitly.
  defp scope_reminders(payload, _event, %{reminders: []}),
    do: Map.put(payload, :reminders_cleared, true)

  defp scope_reminders(payload, _event, %{reminders: _reminders}), do: payload

  defp scope_reminders(payload, event, _changes) do
    if patches_document?(Map.get(event, :provider), payload),
      do: Map.delete(payload, :reminders),
      else: payload
  end

  defp patches_document?(provider, %{raw_ical: _stored_document}),
    do: ProviderConfig.caldav_based?(provider)

  defp patches_document?(_provider, _payload), do: false

  defp write_to_provider(user_id, event, updated, payload, retry, answered) do
    case CalendarEvents.update_event(event.uid, payload, {event.calendar_integration_id, user_id}) do
      :ok ->
        written(user_id, updated, payload)
        {:ok, answered_with(updated, answered.(:ok))}

      {:ok, %{document: document}} = answer ->
        written(user_id, updated, payload)
        share_document(event, payload, document)
        {:ok, answered_with(updated, answered.(answer))}

      # A split Google or Outlook series, which shares no document.
      {:ok, %{tail: _tail}} = answer ->
        written(user_id, updated, payload)
        {:ok, answered_with(updated, answered.(answer))}

      {:error, reason} ->
        {:error, %{reason: reason, retry: queue_retry(retry, user_id, updated, payload, reason)}}
    end
  end

  # `event` may be the one an earlier write answered, whose uninvited guests say
  # nothing of this write.
  defp answered_with(updated, besides),
    do: updated |> Map.replace(:never_invited, []) |> Map.merge(besides)

  defp written(user_id, updated, payload) do
    record_local_edit(user_id, updated, Map.get(payload, :series_timezone))
    # A no-op unless the event holds a recorded video room whose times the
    # change moved.
    EventVideoRooms.rescheduled(updated)
    ExchangeItem.free_old_time(updated, Map.get(payload, :changed_fields, []))
  end

  # The provider rewrote the resource at the payload's href, which other
  # cached rows share (the rest of a CalDAV series). Each of them is given the
  # new document with no ETag, so the next write to any of them starts from
  # what the server now holds.
  defp share_document(event, %{occurrence: %{href: href}}, document),
    do:
      ProviderCalendarResourceQueries.replace_document(
        event.calendar_integration_id,
        href,
        document
      )

  @doc """
  The event as it would read toggled between all-day and timed, its dates or
  times derived in `timezone`: the zone the caller passes `update_event/4` as
  `:timezone`, so the dates and a recurring event's refitted `UNTIL` are read
  on the same calendar. See `Tymeslot.CalendarGrid.AllDay.toggle/2`.

  The grid renders this copy while the write is queued, and writes its timing
  fields (`timing_changes/1`).
  """
  @spec toggle_all_day(map(), String.t()) :: map()
  defdelegate toggle_all_day(event, timezone), to: AllDay, as: :toggle

  @doc "The timing fields of `event`, as `update_event/4` takes them."
  @spec timing_changes(map()) :: changes()
  def timing_changes(event),
    do: Map.take(event, [:all_day, :start_at, :end_at, :start_date, :end_date])

  defp ensure_known_fields!(changes) do
    case Map.keys(changes) -- @editable_fields do
      [] ->
        ensure_transparency!(changes)

      unknown ->
        raise ArgumentError,
              "cannot edit #{inspect(unknown)} on a calendar event; " <>
                "editable fields are #{inspect(@editable_fields)}"
    end
  end

  defp ensure_transparency!(%{transparency: transparency})
       when transparency not in @transparencies do
    raise ArgumentError,
          "transparency must be one of #{inspect(@transparencies)}, got: #{inspect(transparency)}"
  end

  defp ensure_transparency!(_changes), do: :ok

  defp apply_changes(event, changes, opts) do
    event
    |> Map.merge(changes)
    |> normalise_timing()
    |> retarget_rule(event.all_day, Keyword.get(opts, :timezone))
  end

  defp normalise_timing(%{all_day: true} = event), do: %{event | start_at: nil, end_at: nil}
  defp normalise_timing(event), do: %{event | start_date: nil, end_date: nil}

  # RFC 5545 §3.3.10: a rule's UNTIL carries the value type of the event's
  # DTSTART, so flipping all-day leaves a recurring event's existing rule in
  # the wrong form. Every other part of the rule is kept as it was.
  defp retarget_rule(%{all_day: all_day} = updated, all_day, _timezone), do: {:ok, updated}

  defp retarget_rule(updated, _was_all_day, timezone) do
    case RRule.retarget(updated.recurrence_rule,
           all_day: updated.all_day,
           start_date: AllDay.start_date(updated, timezone),
           timezone: timezone
         ) do
      {:ok, rule} -> {:ok, %{updated | recurrence_rule: rule}}
      {:error, :until_before_start} = error -> error
    end
  end

  defp maybe_put_conference(payload, nil), do: payload
  defp maybe_put_conference(payload, change), do: Map.put(payload, :conference_data, change)

  defp queue_retry(:never_queue, _user_id, _event, _payload, _reason), do: :not_queued

  # An edit that leaves the event part of a series, a one-off given a rule
  # among them, is not queued: the offline queue never replays a series
  # member's change (it would rewrite every occurrence), so it would sit
  # there unsent while the grid called it saved.
  defp queue_retry(:queue_recoverable, user_id, event, payload, reason) do
    target = %{uid: event.uid, calendar_integration_id: event.calendar_integration_id}

    with false <- Series.member?(event),
         true <- CalendarEvents.queueable_error?(reason),
         :ok <- CalendarEvents.queue_for_offline_retry(target, :update, payload) do
      # The queue tag writes the edit's own fields, so this is no longer
      # repairing what the tag blanked. It stays for the other half of the
      # job: applying the canonical editable-field set to the cached row and
      # invalidating the organiser's availability, which a queued edit has
      # changed locally whether or not it has reached the server yet.
      record_local_edit(user_id, event, nil)
      :queued
    else
      _not_queued -> :not_queued
    end
  end

  # Deliberately no grid broadcast: the organiser's own grid already shows the
  # edit, and a reload would land in the middle of whatever they do next.
  # A timed series is written in a zone of its own
  # (`ProviderPayload.put_series_zone/2`), recorded on the row so its
  # occurrences are previewed in it until a sync caches them
  # (`Tymeslot.Integrations.Calendar.SeriesPreview`).
  defp record_local_edit(user_id, event, series_zone) do
    attrs =
      event
      |> Map.take(@editable_fields)
      |> then(&if(is_binary(series_zone), do: Map.put(&1, :timezone, series_zone), else: &1))

    case ProviderCalendarEventQueries.apply_local_edit(
           event.calendar_integration_id,
           event.uid,
           attrs
         ) do
      {:ok, _row} ->
        :ok

      {:error, reason} ->
        Logger.warning("Calendar event edit reached the provider but not the cache",
          calendar_integration_id: event.calendar_integration_id,
          reason: LogFormat.reason(reason)
        )
    end

    Availability.changed(user_id)
  end
end
