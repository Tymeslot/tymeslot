defmodule Tymeslot.CalendarGrid.SeriesEdit do
  @moduledoc """
  Editing a member of a recurring series from the grid, in one of the scopes
  of `Tymeslot.CalendarGrid.RecurrenceScope`: this event, this and every
  following one, or all of them.

  `Tymeslot.CalendarGrid.EventEdit.update_event/4` routes an edit here when
  the cached row belongs to a series. What a scope takes depends on how the
  row's provider addresses part of a series, which
  `Tymeslot.Integrations.Calendar.Recurrence.Occurrence.series_family/1` answers once for edits
  and deletes alike:

    * **Google and Outlook** give every occurrence an id of its own. An edit
      of this event only is written to that id, exactly like an edit of a
      one-off event. An edit of all events is written to the series' master,
      named by the occurrence's `recurring_event_id` (see *What every Google
      or Outlook occurrence can take*), and an edit of this and every
      following event splits the series in two there (see *What this and
      every following Google or Outlook occurrence can take*).
    * **The CalDAV family** holds a whole series in one resource. An edit of
      this event only is written as the occurrence's `RECURRENCE-ID` override
      in that resource (see `Calendar.Events.update_event/3`), and every
      cached row of the resource is given the document the server now holds.
      An edit of all events is written to the series' master, and moves the
      whole series when the occurrence moved (see *What every CalDAV
      occurrence can take*). An edit of this and every following event
      splits the series in two there (see *What this and every following
      CalDAV occurrence can take*).
    * **Exchange** has no scoped write. An edit of this event is written to
      the item's own id, as it always has been, and the grid does not ask
      for a scope (`edit_scopes/1` answers `:this_only`); the wider scopes
      are refused with `:unsupported_scope`.

  ## What one CalDAV occurrence can take

  The override carries only what the edit changed, plus the occurrence's
  timing: whatever else the occurrence has is already in the override the
  writer starts from, the master's own lines or an earlier override, and is
  kept as the server wrote it rather than rewritten from the cache. Two edits
  are refused before anything is written, since they are not edits of one
  occurrence: a change of repeat rule (`:unsupported_scope`; the rule belongs
  to the series) and turning one occurrence all-day or back
  (`:value_type_change`; RFC 5545 allows it, but servers disagree about it).

  ## What every CalDAV occurrence can take

  The master takes the fields the edit changed, and a new repeat rule. A
  move of the occurrence moves the series by as much, on the wall clock of
  its zone, with every exception and override (see
  `ICalBuilder.Series.edit_master/5`). A weekly rule's weekdays turn with a
  move to another day; a rule that pins its occurrences in a way a move
  cannot follow, such as the second Monday of the month, refuses it.
  Removing the repeat rule
  is refused (`:unsupported_scope`), as is turning the series all-day or
  back (`:value_type_change`).

  The document the server now holds could move every occurrence, so the
  series' cached rows are not patched: they are deleted, and a full sync of
  the integration is requested, the one the dashboard's Refresh asks for
  (`Tymeslot.Workers.SyncCalDavCalendarWorker.enqueue_full_fetch/1`), which
  brings the series back as the server holds it. What no sync brings back,
  the series' video and the organiser's colour overrides on its occurrences,
  is carried across by `Tymeslot.CalendarGrid.SeriesCarry`, as it is after
  every write below that drops the series' rows.

  ## What this and every following CalDAV occurrence can take

  The same as every occurrence, applied to the occurrences from the edited
  one on. The series is split in two there (`CalDAV.Events.split_series/4`):
  the occurrences from the edited one on move to a new resource in the same
  calendar, which takes the edit, and the series' own resource ends before
  them. An edit of the series' first occurrence is an edit of every
  occurrence, and is written as one, and one of a date the series lists beside
  its rule is refused (`:not_on_rule`), since the rule could not repeat from it. The
  series' rows are then deleted and a
  full sync requested, as for an edit of every occurrence, which brings back
  both halves; the series' recorded video rooms move to the new resource,
  whose occurrences carry its join link on
  (`Tymeslot.CalendarGrid.EventVideoRooms.series_split/3`).

  ## What every Google or Outlook occurrence can take

  The same as every CalDAV occurrence, written to the master the provider
  keeps: the master is read, and patched with only what the edit changed,
  never rewritten from the occurrence, which would take the master's
  recurrence, reminders and zone with it (`Google.SeriesPatch`,
  `Outlook.SeriesPatch`). A move of the occurrence, from where it shows now,
  moves the master by as much on the wall clock of its own zone, and the
  repeat rule and the dates the series excludes follow it. Occurrences
  edited on their own in the provider are not moved; the provider keeps or
  drops them. A master row, which names no master, is refused with
  `:unaddressable_occurrence`, as its delete is.

  The series' rows, the master's own included, are then deleted and a sync
  of the integration requested, the one the dashboard's Refresh asks for
  (`SyncGoogleCalendarWorker.enqueue/1`, `RefreshOutlookCalendarWorker.enqueue/1`).

  ## What this and every following Google or Outlook occurrence can take

  The same as every occurrence, applied to the occurrences from the edited
  one on. The series is split at the occurrence's original start, where the
  series put it (`Occurrence.original_start/1`): the occurrences from there
  on are written as a new series, which takes the edit, and the master is
  then ended before them (`Google.SeriesSplit`, `Outlook.SeriesSplit`). If
  the master cannot be ended, the new series is deleted again and the edit
  fails. An edit of the series' first occurrence is an edit of every
  occurrence, and is written as one.

  The new series is a copy of the master's own fields, not of the provider's
  bookkeeping: Google's Meet link is copied as it is, while an Outlook
  series' Teams meeting is not (creating one would make a new meeting),
  though the join details in its description are. A repeat count the grid
  cannot count as the provider does, such as the second Monday of the month
  for ten months, is refused (`:unsupported_rule`) before anything is
  written, and so is an occurrence whose time the clocks skip on its date
  (`:start_skipped`), which neither provider could start a series at, and a date
  a Google series lists beside its rule (`:not_on_rule`).

  Occurrences from the split on that were edited or cancelled on their own
  are read before anything is written and carried to the new series once
  it is (`Recurrence.SplitExceptions`): each keeps what it had of its own,
  moved with the series, and a cancelled one stays cancelled. Only one
  whose place a new repeat rule no longer has cannot be carried. A
  write that fails after the split is logged, and the edit still succeeds.

  The rows, the sync and the video rooms are handled as for the CalDAV
  split above.

  ## Failure

  A failed write of a series member is never queued for offline replay. The
  CalDAV offline queue refuses to replay a series member, so a queued edit
  would sit in the queue for good while the grid showed it as saved; Google
  and Outlook have no offline queue. A failed write leaves the cached rows
  as they were and requests no sync.

  The exception is a CalDAV write that may have reached the calendar all the
  same: one whose answer was lost (`{:unconfirmed, reason}`), or one refused
  because the series is no longer as it was cached (`:precondition_failed`).
  The rows then stay, since nothing better is known, but a full sync is
  requested, so the grid shows what the calendar holds before the organiser
  makes the edit again.
  """

  alias Tymeslot.Availability
  alias Tymeslot.CalendarGrid.EventDeletion
  alias Tymeslot.CalendarGrid.EventEdit
  alias Tymeslot.CalendarGrid.EventVideoRooms
  alias Tymeslot.CalendarGrid.GuestUpdate
  alias Tymeslot.CalendarGrid.RecurrenceScope
  alias Tymeslot.CalendarGrid.SeriesCarry
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.Recurrence.SeriesStart
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Timezones

  require Logger

  # The fields of a series member an edit can change, in the cache's
  # vocabulary, which the payload shares for these; timing is written when
  # the edit changed it (`changed_fields/3`).
  @override_fields [
    :summary,
    :description,
    :location,
    :colour,
    :reminders,
    :attendees,
    :transparency
  ]

  # The cache fields an edit moves an occurrence or resizes it by.
  @timing_fields [:start_at, :end_at, :start_date, :end_date]

  # What an occurrence's cached row carries of its series, which a write to
  # that one occurrence (a row naming its master) must not send: Google and Outlook address an
  # instance by its own id, and a rule sent with it would ask the provider
  # to make the instance a series of its own. The zone goes with the rule,
  # as `ProviderPayload.put_series_zone/2` adds it only for one.
  @series_only_fields [:recurrence_rule, :recurrence_exceptions, :series_timezone, :timezone]

  @doc """
  The fields of a series member an edit writes as they are, beside its
  timing and repeat rule, in the vocabulary the cache and the payload share.
  """
  @spec override_fields() :: [atom()]
  def override_fields, do: @override_fields

  @doc """
  How a series member whose provider is in `family` may be edited from the
  grid: `{:ok, :single}` outside a series, `{:ok, :series}` when the edit
  takes a scope, and `{:ok, :this_only}` for a member of a series whose
  provider has no scoped write, whose edit is written to that event alone
  (see *Exchange* above).
  """
  @spec edit_scopes(Occurrence.series_family()) :: {:ok, :single | :this_only | :series}
  def edit_scopes(:single), do: {:ok, :single}
  def edit_scopes(family) when family in [:provider_ids, :caldav], do: {:ok, :series}
  def edit_scopes(:unsupported), do: {:ok, :this_only}

  @doc """
  Applies `changes` to `event`, a member of a series whose cached row is
  `stored` and whose provider is in `family`, in `scope`.

  Returns what `EventEdit.update_event/4` returns, except that a failure is
  always `:not_queued` (see the moduledoc).
  """
  @spec update_event(
          pos_integer(),
          map(),
          map() | nil,
          Occurrence.series_family(),
          RecurrenceScope.t(),
          EventEdit.changes(),
          keyword()
        ) :: {:ok, map()} | {:error, EventEdit.failure()}
  def update_event(user_id, event, stored, family, scope, changes, opts)

  def update_event(user_id, event, stored, family, scope, changes, opts)
      when (family == :caldav and scope in [:this_only, :following, :all]) or
             (family == :provider_ids and scope in [:following, :all]) do
    with :ok <- ensure_series_edit(stored, scope, changes),
         {:ok, changes} <- count_what_is_left(scope, stored, changes, opts) do
      user_id
      |> EventEdit.write_edit(
        event,
        stored,
        changes,
        opts,
        :never_queue,
        &address(&1, family, stored, scope, {changes, Keyword.get(opts, :until_timezone)}),
        &after_write(scope, user_id, stored, changes, &1)
      )
      |> resync_when_in_doubt(family, stored)
    end
  end

  def update_event(user_id, event, stored, _family, :this_only, changes, opts),
    do:
      EventEdit.write_edit(
        user_id,
        event,
        stored,
        changes,
        opts,
        :never_queue,
        &{:ok, instance_payload(&1, stored)}
      )

  def update_event(_user_id, _event, _stored, _family, scope, _changes, _opts)
      when scope in [:following, :all],
      do: refuse(:unsupported_scope)

  @doc """
  The rule an edit of `event` and every following occurrence writes to the
  series it starts there, given `rule`, the new repeat rule with its
  `COUNT`, if any, as the organiser gave it for the whole series.

  The occurrences before the split stay where they are, so a `COUNT` is what
  is left of the series: as many as the series' rule makes from its first
  start up to the occurrence (`SeriesStart.count_before/4`) are taken off
  it. The series is read as it is cached now, as `update_event/7` reads it
  when the edit is written. `zone` is the zone the series repeats in, on
  whose wall clock the occurrences are counted. A rule without a `COUNT`
  is answered as it is.

  `{:error, :ends_before}` when nothing is left of the count, and
  `{:error, :start_unknown}` when the series' first start, or where the
  series put the occurrence, has not been read from the calendar, or the
  cached row no longer carries the series' rule.
  """
  @spec following_rule(map(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, :ends_before | :start_unknown}
  def following_rule(event, rule, zone),
    do: following_rule_of_cached(Occurrence.cached_row(event), rule, zone)

  # `following_rule/3` for a `stored` row that is already the cached one.
  defp following_rule_of_cached(stored, rule, zone) do
    case RRule.parse(rule) do
      {:ok, %RRule{count: count} = parsed} when is_integer(count) ->
        with {:ok, before} <- occurrences_before(stored, zone) do
          if count > before,
            do: {:ok, RRule.format(%{parsed | count: count - before})},
            else: {:error, :ends_before}
        end

      _no_count ->
        {:ok, rule}
    end
  end

  defp occurrences_before(stored, zone) do
    with series_rule when is_binary(series_rule) <- Map.get(stored, :recurrence_rule),
         %{} = first <- SeriesStart.of_cached(stored),
         %{} = slot <- SeriesStart.slot_of_cached(stored) do
      {:ok,
       SeriesStart.count_before(
         Map.get(stored, :provider),
         series_rule,
         in_zone(first, zone),
         in_zone(slot, zone)
       )}
    else
      _not_read -> {:error, :start_unknown}
    end
  end

  defp in_zone(%DateTime{} = at, zone) do
    if Timezones.valid?(zone), do: DateTime.shift_zone!(at, zone), else: at
  end

  defp in_zone(%Date{} = date, _zone), do: date

  # A new rule written from the split counts what is left of the series as
  # it is when the edit is written (`following_rule/3`, from `stored`, the
  # row already read for the write), not as it was when
  # the organiser chose the rule: a sync since may have moved its start or
  # changed its rule. The rule's end day was chosen in `:until_timezone`,
  # the zone the series repeats in.
  defp count_what_is_left(:following, stored, %{recurrence_rule: rule} = changes, opts)
       when is_binary(rule) do
    zone = Keyword.get(opts, :until_timezone) || Map.get(stored, :timezone)

    case following_rule_of_cached(stored, rule, zone) do
      {:ok, rule} -> {:ok, %{changes | recurrence_rule: rule}}
      {:error, reason} -> refuse(reason)
    end
  end

  defp count_what_is_left(_scope, _stored, changes, _opts), do: {:ok, changes}

  # A row naming its master is one instance of it; a master's own row (a
  # series Tymeslot created) is the series, and keeps its rule.
  defp instance_payload(payload, %{recurring_event_id: master_id})
       when is_binary(master_id) and master_id != "",
       do: Map.drop(payload, @series_only_fields)

  defp instance_payload(payload, _stored), do: payload

  defp ensure_series_edit(%{} = stored, scope, changes) do
    cond do
      Map.get(changes, :all_day, stored.all_day) != stored.all_day ->
        refuse(:value_type_change)

      rule_refused?(scope, stored, changes) ->
        refuse(:unsupported_scope)

      true ->
        :ok
    end
  end

  # Without its cached row nothing says which occurrence of which resource
  # the event is.
  defp ensure_series_edit(nil, _scope, _changes), do: refuse(:unaddressable_occurrence)

  # One occurrence cannot take a rule of its own: the rule is the series'.
  # Every occurrence can take a new rule, but not none: a series whose rule
  # is taken away is one event, whose exceptions and overrides would name
  # slots that no longer exist.
  defp rule_refused?(:this_only, stored, changes), do: rule_changed?(stored, changes)

  defp rule_refused?(scope, _stored, changes) when scope in [:following, :all],
    do: Map.has_key?(changes, :recurrence_rule) and is_nil(changes.recurrence_rule)

  defp rule_changed?(stored, changes),
    do: Map.get(changes, :recurrence_rule, stored.recurrence_rule) != stored.recurrence_rule

  # The payload of the whole occurrence becomes an edit of the series. For
  # CalDAV, its resource: its href and the occurrence's key address it, the
  # scope says whether the writer edits the occurrence's override or the
  # master, and the cached document and ETag are what the writer rewrites.
  # For Google and Outlook, its master, named by the occurrence, with where
  # the occurrence shows now, which is what a move of it is measured from.
  defp address(payload, family, stored, scope, {changes, until_timezone}) do
    fields = changed_fields(scope, stored, changes)

    case family do
      :caldav -> address_fields(payload, stored, scope, fields)
      :provider_ids -> address_master(payload, stored, scope, fields, until_timezone)
    end
  end

  # The payload keys the edit changed. Timing is among them only when the
  # edit moved the occurrence or changed how long it lasts: the writer reads
  # timing it is given as where the occurrence is going, so timing carried
  # from the cache would pin it, and the series with it, where the cache
  # last saw it, undoing a change made on the server since.
  defp changed_fields(:this_only, stored, changes) do
    fields = Enum.filter(@override_fields, &Map.has_key?(changes, &1))
    if timing_changed?(stored, changes), do: [:start_time, :end_time | fields], else: fields
  end

  defp changed_fields(scope, stored, changes) when scope in [:following, :all] do
    fields = changed_fields(:this_only, stored, changes)
    if rule_changed?(stored, changes), do: [:recurrence_rule | fields], else: fields
  end

  defp timing_changed?(stored, changes) do
    Enum.any?(@timing_fields, fn field ->
      Map.has_key?(changes, field) and not same_value?(changes[field], Map.get(stored, field))
    end)
  end

  defp same_value?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_value?(%Date{} = a, %Date{} = b), do: Date.compare(a, b) == :eq
  defp same_value?(a, b), do: a == b

  defp address_fields(payload, %{provider_event_id: href} = stored, scope, fields)
       when is_binary(href) and href != "" do
    with {:ok, key} <- Occurrence.occurrence_key(stored) do
      occurrence = %{
        href: href,
        key: key,
        scope: scope,
        timezone: stored.timezone,
        document: stored.raw_ical,
        etag: stored.etag,
        changes: Map.take(payload, fields)
      }

      {:ok, Map.put(payload, :occurrence, occurrence)}
    end
  end

  defp address_fields(_payload, _stored, _scope, _fields),
    do: {:error, :unaddressable_occurrence}

  # A row naming no master is the master itself, or an event the sync could
  # not place in its series; neither says which series to edit. A split also
  # needs the occurrence's original start, where the series is cut.
  #
  # A new rule's UNTIL is an instant ending the day the organiser chose in
  # `until_timezone`, so that is the zone its end date is read back in. The
  # master's own zone can disagree with the cached row's, which is where the
  # editor took the zone from, and would move the end by a day.
  defp address_master(payload, %{recurring_event_id: master_id} = stored, scope, fields, until_tz)
       when is_binary(master_id) and master_id != "" do
    occurrence = %{
      scope: scope,
      master_id: master_id,
      until_timezone: until_tz,
      start: if(stored.all_day, do: stored.start_date, else: stored.start_at),
      end: if(stored.all_day, do: stored.end_date, else: stored.end_at),
      changes: Map.take(payload, fields)
    }

    with {:ok, occurrence} <- put_slot(occurrence, scope, stored),
         do: {:ok, Map.put(payload, :occurrence, occurrence)}
  end

  defp address_master(_payload, _stored, _scope, _fields, _until_timezone),
    do: {:error, :unaddressable_occurrence}

  defp put_slot(occurrence, :all, _stored), do: {:ok, occurrence}

  defp put_slot(occurrence, :following, stored) do
    with {:ok, slot} <- Occurrence.original_start(stored),
         do: {:ok, Map.put(occurrence, :slot, slot)}
  end

  # Runs once the provider accepted the write, with what it answered. Answers
  # what the write leaves the edited event with besides the edit.
  defp after_write(:this_only, _user_id, _stored, _changes, _answer), do: %{}

  defp after_write(:all, user_id, stored, changes, _answer),
    do: resync_series(user_id, stored, {:edited, changes})

  defp after_write(:following, user_id, stored, changes, answer) do
    case answer do
      {:ok, %{tail: %{uid: uid} = tail}} when is_binary(uid) ->
        EventVideoRooms.series_split(stored, uid, tail_address(tail))
        resync_series(user_id, stored, {:split, changes, %{uid: uid, id: tail_address(tail)}})

      # An edit of the series' first occurrence, written as one of every
      # occurrence.
      _whole_series ->
        resync_series(user_id, stored, {:edited, changes})
    end
  end

  # How the provider addresses the series a split made: a CalDAV resource by
  # its href, a Google or Outlook series by its id.
  defp tail_address(%{href: href}), do: href
  defp tail_address(%{id: id}), do: id

  defp resync_when_in_doubt({:error, %{reason: reason}} = failure, :caldav, stored) do
    if in_doubt?(reason), do: request_sync(stored.provider, stored.calendar_integration_id)
    failure
  end

  defp resync_when_in_doubt(result, _family, _stored), do: result

  defp in_doubt?({:unconfirmed, _reason}), do: true
  defp in_doubt?(reason), do: reason == :precondition_failed

  # Every cached row of the series now names a slot the series may have left,
  # or, once split, an occurrence another resource now holds, so the rows are
  # dropped and a sync brings the series back as the server
  # holds it; what the write answered is not expanded here, the sync's job.
  #
  # The write addressed the series, so its address is known; it is read again
  # here rather than threaded through, from the same row.
  #
  # What only Tymeslot knows of the series, its video and the organiser's
  # colours, is read before the rows go and carried to the series as the
  # write left it (`SeriesCarry`), for the sync to find. The edited event
  # keeps which entry its guests hold and which guests it removed uninvited, for
  # the emails about the edit, and the series it is in now, to be found again by
  # (`RewrittenOccurrence`).
  defp resync_series(user_id, %{calendar_integration_id: integration_id} = stored, write) do
    # Sent first: what they tell the guests is part of what is carried.
    never_invited =
      GuestUpdate.send_held_membership(stored, user_id, first_occurrence_changes(write))

    :ok = GuestUpdate.send_held_in_series(stored)
    carried = SeriesCarry.plan(user_id, stored, write)

    with {:ok, address} <- Occurrence.series_address(stored),
         do: EventDeletion.delete_series_rows(integration_id, address)

    SeriesCarry.carry(carried)
    Availability.changed(user_id)
    request_sync(stored.provider, integration_id)

    %{
      guest_entry: SeriesCarry.guest_entry(carried),
      written_series: written_series(stored, write),
      never_invited: never_invited
    }
  end

  # Held invitations are written from the series' first occurrence, which a split
  # at a later one leaves as it was.
  defp first_occurrence_changes({:edited, changes}), do: changes
  defp first_occurrence_changes({:split, _changes, _tail}), do: %{}

  defp written_series(stored, write) do
    case {Occurrence.series_address(stored), write} do
      {{:ok, {kind, _id}}, {:split, _changes, %{id: tail_id}}} -> {kind, tail_id}
      {{:ok, address}, {:edited, _changes}} -> address
      {{:error, _unaddressable}, _write} -> nil
    end
  end

  @doc """
  Requests the sync the dashboard's Refresh asks for of the integration
  `integration_id`, whose provider is `provider`, after a write that changed
  a whole series: a full fetch for the CalDAV family, whose delta sync could
  miss the change. A failure to enqueue is logged rather than returned, since
  the write it follows has already happened.
  """
  @spec request_sync(String.t() | atom(), pos_integer()) :: :ok
  def request_sync(provider, integration_id) do
    %{provider: to_string(provider), id: integration_id}
    |> SyncSchedule.request_sync()
    |> log_unqueued(integration_id)
  end

  @doc """
  Requests a sync of the integration `integration_id`, whose provider is
  `provider`, after a write that cached a new series as one row standing in
  for it, as `request_sync/2` does, except that a sync waiting out an
  error's backoff is left to it
  (`SyncSchedule.request_sync_unless_backing_off/1`). Nothing is missing
  from the grid meanwhile, since the series is previewed from that row, so
  a failing provider is not asked again before its backoff ends.
  """
  @spec request_sync_unless_backing_off(String.t() | atom(), pos_integer()) :: :ok
  def request_sync_unless_backing_off(provider, integration_id) do
    %{provider: to_string(provider), id: integration_id}
    |> SyncSchedule.request_sync_unless_backing_off()
    |> log_unqueued(integration_id)
  end

  defp log_unqueued({:ok, _job_or_backing_off}, _integration_id), do: :ok

  defp log_unqueued({:error, reason}, integration_id) do
    Logger.warning("Could not request a sync after writing a whole series",
      calendar_integration_id: integration_id,
      reason: LogFormat.reason(reason)
    )
  end

  defp refuse(reason), do: {:error, %{reason: reason, retry: :not_queued}}
end
