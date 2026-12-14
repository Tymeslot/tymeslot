defmodule Tymeslot.CalendarGrid.EventDeletion do
  @moduledoc """
  Deleting a calendar-grid event: the provider delete, the Tymeslot meeting
  it may have been booked as, and the cached row the grid reads. Whenever the
  row changes, the organiser's cached availability is invalidated so the
  booking page stops treating the slot as taken.

  ## Linked meetings

  An event that is the calendar copy of a Tymeslot booking takes the booking
  with it: once the provider has deleted it, the meeting is reconciled as
  externally deleted (see `BookingCopy.delete_event_and_reconcile/4`), and the
  result says whether that went through. A failed delete reconciles nothing.

  ## Recurring events

  A member of a series is deleted in one of two scopes, `:occurrence` (this
  event) or `:series` (all of them), and `deletion_scopes/1` says whether an
  event takes one. Both read the cached row rather than the event they were
  handed, because callers pass only the fields that address the event.

    * Google and Outlook give every occurrence an id of its own, so an
      occurrence is deleted by that id and the series by its master's.
    * The CalDAV family holds a whole series in one resource. An occurrence is
      deleted by rewriting the resource without it (see
      `Calendar.Events.delete_event/3`), after which every other cached row of
      the resource carries the new document. The series is deleted with the
      resource.
    * Exchange has no scoped delete, so its series are refused with
      `:recurring_event`.

  A series is never a Tymeslot booking, so deleting any part of one
  reconciles no meeting, and a room the series shares stays until the whole
  series goes.

  ## Telling the attendees

  With `notify_attendees: true` the attendees are sent a cancellation once
  the provider has deleted the event, built from the cached row as it was
  (see `AttendeeNotifications.event_deleted_confirm/3`), and the result says
  whether it went out as `:attendees_notified`. Nothing is sent for a delete
  that failed or was queued for a retry, since the event is still in the
  calendar, nor for a booking, whose cancelled meeting tells its attendee
  itself.

  ## An event that is already gone

  A delete the calendar answers with `:not_found` counts as done once no
  writable calendar of the account has the event, series and occurrences
  included (see `Calendar.Events.delete_confirmed/3`): the attendees are told
  and the local traces go as after any delete. An event found on another
  calendar of the account, moved there since the last sync, is still there,
  so its delete fails with `:not_found` and nothing changes here. When the
  calendar cannot tell whether the event is gone, the delete fails with
  `:unconfirmed`, and nothing changes either: an Outlook series is looked for
  by its iCalendar UID, so one whose UID is not cached cannot be found
  anywhere, and the occurrence's own UID names only that occurrence.

  ## Failure

  A failed delete is queued for replay on the next sync under the rule
  stated in `Tymeslot.CalendarGrid.EventCreation`. The queue marks the
  cached row `locally_deleted`, and the replay removes it once the server has
  deleted the event.

  A failed delete of a series member is never queued: the queue replays a
  delete as a DELETE of the whole resource, which would widen a CalDAV
  occurrence delete to its series.

  Only a delete the calendar refused is reported as a failure. Once the
  provider has removed the event there is nothing left to retry, so the
  local tidying that follows (the linked meeting, the cached row, the
  organiser's cached availability) can fail without changing the answer: the
  failure is logged, and the delete still returns `{:ok, deleted}`. The
  linked meeting is the one such step the organiser is told about, as
  `:cancel_failed`.
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.CalendarGrid.BookingCopy
  alias Tymeslot.CalendarGrid.EditGuard
  alias Tymeslot.CalendarGrid.EventVideoDiscard
  alias Tymeslot.CalendarGrid.EventVideoRooms
  alias Tymeslot.CalendarGrid.ExchangeItem
  alias Tymeslot.CalendarGrid.Occurrence
  alias Tymeslot.CalendarGrid.UndeliveredUpdates
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingState

  @type event :: %{
          required(:uid) => String.t(),
          required(:calendar_integration_id) => pos_integer(),
          optional(:provider_event_id) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc "How much of a series a delete takes: the one occurrence, or all of it."
  @type scope :: :occurrence | :series

  @typedoc """
  What happened to the Tymeslot meeting the event was booked as: `:none` when
  it was not a booking, `:cancelled` when the meeting was cancelled with it,
  `:cancel_failed` when the event is gone but the meeting could not be
  cancelled.
  """
  @type linked_meeting :: :none | :cancelled | :cancel_failed

  @typedoc """
  Whether the attendees were sent a cancellation: `:sent`; `:none` when none
  was asked for or nobody was left to tell; `:failed` when the event is gone
  but the cancellation could not be enqueued.
  """
  @type attendees_notified :: :sent | :none | :failed

  @type deleted :: %{
          uid: String.t(),
          integration_id: pos_integer(),
          linked_meeting: linked_meeting(),
          attendees_notified: attendees_notified()
        }

  @type option :: {:notify_attendees, boolean()}

  @type failure :: %{reason: term(), retry: :queued | :not_queued}

  @doc """
  How `event` may be deleted from the grid: `{:ok, :single}` for an event
  outside any series, `{:ok, :series}` for a member of one, whose delete then
  takes a scope, and `{:error, :recurring_event}` for a series whose provider
  has no scoped delete (Exchange). Reads the cached row, as `delete_event/3`
  does.
  """
  @spec deletion_scopes(map()) :: {:ok, :single | :series} | {:error, :recurring_event}
  def deletion_scopes(event) do
    case event |> Occurrence.cached_row() |> Occurrence.series_family() do
      :single -> {:ok, :single}
      :unsupported -> {:error, :recurring_event}
      _family -> {:ok, :series}
    end
  end

  @doc """
  Whether deleting `event` would tell anyone, asked before the calendar
  offers a delete without a confirmation: `{:notifies, :booking}` when it is
  the calendar copy of a live Tymeslot booking, whose meeting the delete
  cancels; `{:notifies, {:attendees, count}}` when `user_id` organises it
  and it has attendees with an address; `:silent` otherwise. The copy of a
  meeting that is no longer live (cancelled, declined, expired or voided) is
  always `:silent`: it deletes like a plain event, and its guests were told
  when the booking ended, so the delete never offers to email them again.
  """
  @spec notice(pos_integer(), map()) ::
          :silent | {:notifies, :booking | {:attendees, pos_integer()}}
  def notice(user_id, event) do
    case booking_link(event) do
      :live ->
        {:notifies, :booking}

      :ended ->
        :silent

      :none ->
        case AttendeeNotifications.event_deleted(event, addressed_attendees(event), user_id) do
          {:needs_confirmation, count} -> {:notifies, {:attendees, count}}
          {:ok, _nobody} -> :silent
        end
    end
  end

  # Whether the event is the copy of a meeting that still expects its
  # calendar event (`:live`, deleting it cancels the meeting), of one that
  # has ended (`:ended`), or of none.
  defp booking_link(event) do
    case ExternalCalendar.find_meeting_by_calendar_event(
           event.calendar_integration_id,
           Map.get(event, :provider_event_id),
           event.uid
         ) do
      {:ok, meeting} ->
        if MeetingState.expects_calendar_event?(meeting), do: :live, else: :ended

      {:error, :not_found} ->
        :none
    end
  end

  @doc "Whether `event` is the synced calendar copy of a Tymeslot booking."
  @spec booking_copy?(map()) :: boolean()
  def booking_copy?(event) do
    CalendarEvents.event_linked_to_booking?(
      event.calendar_integration_id,
      Map.get(event, :provider_event_id),
      event.uid
    )
  end

  @doc """
  The events of `events` that are booking copies, by the rule `booking_copy?/1`
  asks of one (a meeting on the same integration with the event's provider
  event id, or with the event's uid as its `calendar_uid`), in one query for
  them all.
  """
  @spec booking_copies([map()]) :: [map()]
  def booking_copies([]), do: []

  def booking_copies(events) do
    links =
      ExternalCalendar.list_calendar_links(
        events |> Enum.map(& &1.calendar_integration_id) |> Enum.uniq(),
        present(events, &Map.get(&1, :provider_event_id)),
        present(events, & &1.uid)
      )

    keys =
      links
      |> Enum.flat_map(fn {integration_id, provider_event_id, calendar_uid} ->
        [
          {integration_id, :provider_event_id, provider_event_id},
          {integration_id, :uid, calendar_uid}
        ]
      end)
      |> MapSet.new()

    Enum.filter(events, &linked?(&1, keys))
  end

  defp present(events, field),
    do: events |> Enum.map(field) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  # A nil identifier links nothing, as `booking_copy?/1` looks neither up.
  defp linked?(event, keys) do
    Enum.any?(
      [provider_event_id: Map.get(event, :provider_event_id), uid: event.uid],
      fn {field, value} ->
        value != nil and MapSet.member?(keys, {event.calendar_integration_id, field, value})
      end
    )
  end

  defp addressed_attendees(event) do
    event
    |> Map.get(:attendees)
    |> List.wrap()
    |> Enum.map(&Attendee.normalise/1)
    |> Enum.reject(&(is_nil(&1.email) or &1.email == ""))
  end

  @doc """
  Deletes `event` from its calendar on behalf of `user_id`, cancels the
  meeting it was booked as, and removes its cached row.

  The event is addressed by its `:provider_event_id` when it has one, and by
  its iCal UID otherwise. For a member of a series, `scope` says whether the
  one occurrence or the whole series goes (see the moduledoc); it is ignored
  for any other event.

  `opts` takes `notify_attendees: true` to send the attendees a cancellation
  once the event is deleted (see the moduledoc).

  An event `EditGuard.write_gates/3` refuses, for a change that is not one
  of timing, is refused with its reason and `retry: :not_queued` before
  anything is written: one not on a writable calendar of the organiser's
  own, or held by live seats. The calendar copy of a booking may be
  deleted.

  Returns `{:ok, deleted}`, or `{:error, %{reason: reason, retry: :queued |
  :not_queued}}` where `:queued` means the delete will be replayed on the
  next sync. A series member is refused with `:recurring_event` when its
  provider has no scoped delete, with `:unaddressable_occurrence` or
  `:unaddressable_series` when its cached row does not say which occurrence
  or series it is, and with `:unconfirmed` when the calendar answered 404
  but could not say whether the event is gone (see the moduledoc).
  """
  @spec delete_event(pos_integer(), event(), scope(), [option()]) ::
          {:ok, deleted()} | {:error, failure()}
  def delete_event(user_id, event, scope \\ :occurrence, opts \\ [])
      when scope in [:occurrence, :series] do
    case EditGuard.write_gates(user_id, event, :change) do
      :ok -> delete_allowed(user_id, event, scope, Keyword.get(opts, :notify_attendees, false))
      {:error, reason} -> {:error, %{reason: reason, retry: :not_queued}}
    end
  end

  defp delete_allowed(user_id, event, scope, notify?) do
    stored = Occurrence.cached_row(event)

    case Occurrence.series_family(stored) do
      :single -> delete_single_event(user_id, event, stored, notify?)
      :unsupported -> {:error, %{reason: :recurring_event, retry: :not_queued}}
      family -> delete_series_member(user_id, event, stored, family, {scope, notify?})
    end
  end

  defp delete_single_event(
         user_id,
         %{uid: uid, calendar_integration_id: integration_id} = event,
         stored,
         notify?
       ) do
    provider_event_id = Map.get(event, :provider_event_id)

    # The event's own id and the calendar it is on, without which a Google or
    # Outlook delete addresses only the default booking calendar; its start
    # narrows the search for one moved since the sync (`Provider.event_ref/0`).
    opts =
      compact(
        provider_event_id: provider_event_id,
        calendar_id: Map.get(event, :provider_calendar_id),
        lookup: %{start: Map.get(stored, :start_at) || Map.get(stored, :start_date)}
      )

    case BookingCopy.delete_event_and_reconcile(
           uid,
           provider_event_id,
           {integration_id, user_id},
           opts
         ) do
      {:ok, result} ->
        linked_meeting = linked_meeting(result)
        notified = notify_attendees(notify? and linked_meeting == :none, stored, user_id, :single)
        purge_local_traces(user_id, event, stored, :single)

        {:ok,
         %{
           uid: uid,
           integration_id: integration_id,
           linked_meeting: linked_meeting,
           attendees_notified: notified
         }}

      # Not queued: the replayed delete would take the same 404 for done.
      {:error, {:unconfirmed, reason}} ->
        {:error, %{reason: reason, retry: :not_queued}}

      {:error, reason} ->
        {:error, %{reason: reason, retry: queue_retry(event, reason)}}
    end
  end

  # Addressed from the cached row alone, which is what says which occurrence
  # and series the event is. No meeting is reconciled: a series is never a
  # Tymeslot booking, and a CalDAV occurrence shares its href with the whole
  # series, so a meeting matched by it would be cancelled for one occurrence.
  defp delete_series_member(
         user_id,
         %{uid: uid, calendar_integration_id: integration_id} = event,
         stored,
         family,
         {scope, notify?}
       ) do
    with {:ok, opts, removal} <- series_delete(family, scope, stored),
         opts = [lookup: series_lookup(scope, stored)] ++ opts,
         {:ok, removal} <- provider_delete(uid, {integration_id, user_id}, opts, removal) do
      notified = notify_attendees(notify?, stored, user_id, scope)
      purge_local_traces(user_id, event, stored, removal)

      {:ok,
       %{
         uid: uid,
         integration_id: integration_id,
         linked_meeting: :none,
         attendees_notified: notified
       }}
    else
      {:error, {:unconfirmed, reason}} -> {:error, %{reason: reason, retry: :not_queued}}
      {:error, reason} -> {:error, %{reason: reason, retry: :not_queued}}
    end
  end

  # A series moved to another calendar is found by its own UID, which an
  # occurrence's row is not cached under. An unknown series UID stays nil in
  # the lookup rather than falling back to the occurrence's, whose absence
  # would pass for the series'; the provider then answers `:unconfirmed`.
  defp series_lookup(scope, stored) do
    master_id = Map.get(stored, :recurring_event_id)
    uid = SeriesIdentity.series_uid(stored) || if(master_id in [nil, ""], do: stored.uid)
    lookup = %{uid: uid, ical_uid: uid}

    if scope == :occurrence, do: Map.put(lookup, :series_master_id, master_id), else: lookup
  end

  defp series_delete(:provider_ids, :occurrence, %{recurring_event_id: master_id} = stored)
       when is_binary(master_id) and master_id != "",
       do: {:ok, provider_ids_opts(stored, stored.provider_event_id), :occurrence}

  # A row naming no master is the master itself, whose id would take the whole
  # series.
  defp series_delete(:provider_ids, :occurrence, _stored),
    do: {:error, :unaddressable_occurrence}

  # The whole series goes by the address that names it: the master's id, or
  # the resource's href.
  defp series_delete(_family, :series, stored) do
    with {:ok, {_kind, id} = address} <- Occurrence.series_address(stored),
         do: {:ok, provider_ids_opts(stored, id), address}
  end

  defp series_delete(:caldav, :occurrence, %{provider_event_id: href} = stored)
       when is_binary(href) and href != "",
       do: caldav_occurrence_delete(stored, href)

  defp series_delete(:caldav, :occurrence, _stored), do: {:error, :unaddressable_occurrence}

  defp caldav_occurrence_delete(stored, href) do
    with {:ok, key} <- Occurrence.occurrence_key(stored) do
      occurrence = %{
        href: href,
        key: key,
        timezone: Map.get(stored, :timezone),
        document: Map.get(stored, :raw_ical),
        etag: Map.get(stored, :etag)
      }

      {:ok, [provider_event_id: href, occurrence: occurrence], {:caldav_occurrence, href, nil}}
    end
  end

  defp provider_ids_opts(stored, provider_event_id),
    do:
      compact(
        provider_event_id: provider_event_id,
        calendar_id: Map.get(stored, :provider_calendar_id)
      )

  defp provider_delete(uid, context, opts, removal) do
    case CalendarEvents.delete_confirmed(uid, context, opts) do
      {:ok, %{document: document}} -> {:ok, with_document(removal, document)}
      {:ok, _deleted_or_already_gone} -> {:ok, removal}
      {:error, reason} -> {:error, reason}
    end
  end

  defp with_document({:caldav_occurrence, href, _document}, document),
    do: {:caldav_occurrence, href, document}

  defp with_document(removal, _document), do: removal

  # `removal` is what the cached rows lose, now the provider has deleted:
  # `:single` or `:occurrence`, the event's own row;
  # `{:caldav_occurrence, href, document}`, the occurrence's row, with the
  # resource's new document on its siblings (all of them when `nil`, the
  # resource having been deleted); a series address (`{:master, master_id}`
  # or `{:resource, href}`), every row of the series.
  #
  # Every step runs after the event has already gone from the calendar, so none
  # of them may turn a delete that happened into one the organiser is told to
  # retry. A cached row that outlives its event is removed by the next sync
  # anyway, a video room left behind falls due to the nightly expiry scan, and
  # a stale availability entry expires on its own; a message telling the
  # organiser to delete an event that no longer exists does not recover. They
  # are rescued one by one so a failing room clean-up still leaves the cached
  # row deleted and the availability invalidated.
  defp purge_local_traces(
         user_id,
         %{uid: uid, calendar_integration_id: integration_id} = event,
         stored,
         removal
       ) do
    context = %{user_id: user_id, calendar_integration_id: integration_id}

    after_delete("ask for the sync that frees the event's time", context, fn ->
      ExchangeItem.free_old_time(stored)
    end)

    # Read before the rows go, which name the uids of a series' occurrences.
    after_delete("forget the event's undelivered update notices", context, fn ->
      UndeliveredUpdates.events_deleted(
        user_id,
        integration_id,
        purged_uids(integration_id, uid, removal)
      )
    end)

    after_delete("delete the cached event rows", context, fn ->
      purge_cached_rows(integration_id, uid, removal)
    end)

    # Run once the cached rows are gone, since a room another cached event
    # still carries is left in place: the rest of a series keeps its room
    # while any of it remains, and loses it with the last row, and the earlier
    # half of a split series keeps the room its deleted later half was
    # recorded with.
    after_delete("delete the event's video rooms", context, fn ->
      :ok = delete_recorded_rooms(event, stored, removal)
    end)

    # Read off the cached row, since the caller passes only the fields that
    # address the event: its link names the room no record holds (a Zoom
    # meeting's).
    after_delete("delete the event's unrecorded video room", context, fn ->
      :ok = EventVideoDiscard.event_deleted(user_id, stored)
    end)

    after_delete("invalidate cached availability", context, fn ->
      Availability.changed(user_id)
    end)
  end

  # An occurrence leaves the rooms its series still uses. Its row cannot be
  # trusted to say so: a CalDAV occurrence edited on its own carries no repeat
  # rule, and shares its href with the room recorded for the series.
  defp delete_recorded_rooms(event, _stored, :single), do: EventVideoRooms.event_deleted(event)
  defp delete_recorded_rooms(_event, _stored, :occurrence), do: :ok

  defp delete_recorded_rooms(_event, stored, {:caldav_occurrence, _href, nil}),
    do: EventVideoRooms.series_deleted(stored)

  defp delete_recorded_rooms(_event, _stored, {:caldav_occurrence, _href, _document}), do: :ok
  defp delete_recorded_rooms(_event, stored, _series), do: EventVideoRooms.series_deleted(stored)

  # The uids of the cached rows `purge_cached_rows/3` deletes.
  defp purged_uids(_integration_id, uid, removal) when removal in [:single, :occurrence],
    do: [uid]

  defp purged_uids(integration_id, _uid, {:caldav_occurrence, href, nil}),
    do: purged_uids(integration_id, nil, {:resource, href})

  defp purged_uids(_integration_id, uid, {:caldav_occurrence, _href, _document}), do: [uid]

  defp purged_uids(integration_id, _uid, address),
    do: integration_id |> ProviderCalendarSeriesQueries.list_rows(address) |> Enum.map(& &1.uid)

  defp purge_cached_rows(integration_id, uid, removal) when removal in [:single, :occurrence] do
    {:ok, _deleted_or_missing} = ProviderCalendarEventQueries.delete_by_uid(integration_id, uid)
  end

  # Nothing of the series was left, so the server deleted the resource.
  defp purge_cached_rows(integration_id, _uid, {:caldav_occurrence, href, nil}),
    do: purge_cached_rows(integration_id, nil, {:resource, href})

  defp purge_cached_rows(integration_id, uid, {:caldav_occurrence, href, document}) do
    {:ok, _deleted_or_missing} = ProviderCalendarEventQueries.delete_by_uid(integration_id, uid)
    ProviderCalendarResourceQueries.replace_document(integration_id, href, document)
  end

  defp purge_cached_rows(integration_id, _uid, address),
    do: delete_series_rows(integration_id, address)

  @doc """
  Deletes every cached row of the series at `address` in the integration
  `integration_id`: a Google or Outlook master's occurrences and the master's
  own row when cached, or every row of a CalDAV resource. Shared by every
  write that leaves the cached series stale: a series-wide delete, edit or
  move.

  The series' attendee entries are held first (`SeriesEntries.hold/2`): the
  cache is empty until the next sync, and the daily prune must not take
  that for a series gone.
  """
  @spec delete_series_rows(pos_integer(), Occurrence.series_address()) :: :ok
  def delete_series_rows(integration_id, address) do
    SeriesEntries.hold(integration_id, address)
    drop_series_rows(integration_id, address)
  end

  defp drop_series_rows(integration_id, {:master, master_id}) do
    ProviderCalendarEventQueries.delete_by_recurring_event_ids(integration_id, [master_id])
    ProviderCalendarEventQueries.delete_by_provider_event_ids(integration_id, [master_id])
    SeriesRules.forget_orphans(integration_id)
  end

  defp drop_series_rows(integration_id, {:resource, href}) do
    ProviderCalendarEventQueries.delete_by_provider_event_ids(integration_id, [href])
    :ok
  end

  defp after_delete(step, context, fun) do
    fun.()
    :ok
  rescue
    error ->
      ErrorTracking.report_error(error, __STACKTRACE__, Map.put(context, :step, step))
  end

  # Runs once the provider has deleted the event, and before the cached rows
  # go: a cancellation of the whole series reads them for the occurrences the
  # guests were emailed about on their own. Like the local tidying, a failure
  # here cannot undo the delete, so it is reported rather than raised.
  defp notify_attendees(false, _stored, _user_id, _scope), do: :none

  defp notify_attendees(true, stored, user_id, scope) do
    case AttendeeNotifications.event_deleted_confirm(stored, user_id, email_scope(scope)) do
      {:ok, :sent} -> :sent
      {:ok, :noop} -> :none
      {:error, reason} -> notify_failed(stored, user_id, error: LogFormat.reason(reason))
    end
  rescue
    error ->
      notify_failed(stored, user_id,
        error: LogFormat.reason(error),
        stacktrace: LogFormat.stacktrace(__STACKTRACE__)
      )
  end

  # `failure` is already rendered through `LogFormat`: a raw reason or a
  # stacktrace formatted with its arguments can carry the event's attendees.
  defp notify_failed(stored, user_id, failure) do
    Logger.error(
      "Calendar grid delete: could not enqueue the attendees' cancellation",
      [
        user_id: user_id,
        calendar_integration_id: Map.get(stored, :calendar_integration_id),
        uid: Map.get(stored, :uid)
      ] ++ failure
    )

    :failed
  end

  defp email_scope(:series), do: :series
  defp email_scope(_scope), do: :occurrence

  defp compact(opts), do: Enum.reject(opts, fn {_key, value} -> is_nil(value) end)

  defp linked_meeting(%{meeting_attendee_email: _email, reconcile_result: :ok}), do: :cancelled

  defp linked_meeting(%{meeting_attendee_email: _email, reconcile_result: {:error, _reason}}),
    do: :cancel_failed

  defp linked_meeting(_result), do: :none

  # A queued delete has not reached the calendar yet: the event is still on
  # the server and the grid puts it back. The organiser's availability is
  # therefore left alone until the delete actually lands, so a slot the event
  # still occupies is not offered to bookers in the meantime.
  defp queue_retry(%{uid: uid, calendar_integration_id: integration_id}, reason) do
    target = %{uid: uid, calendar_integration_id: integration_id}

    with true <- CalendarEvents.queueable_error?(reason),
         :ok <- CalendarEvents.queue_for_offline_retry(target, :delete, %{}) do
      :queued
    else
      _not_queued -> :not_queued
    end
  end
end
