defmodule Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries do
  @moduledoc """
  Database queries for cached calendar events.

  Provides read and write operations for the provider_calendar_events table, which stores
  events fetched from external calendar providers keyed by (calendar_integration_id, uid).

  ## Deleting rows

  The deletes here (`delete_by_uid/2`, `delete_by_uids/2`,
  `delete_by_provider_event_ids/2`, `delete_by_recurring_event_ids/2`) are
  for events confirmed gone: deleted here, reported deleted by a sync, or
  missing from a complete listing of their calendar. Each also deletes the
  organiser's bookability choices (`event_bookability_overrides`) that no
  remaining row of the integration carries, since the table has no foreign
  key to the event. A row that is only temporarily absent (a failed read,
  a deselected calendar) must not go through them.
  """

  import Ecto.Query, warn: false

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideQueries
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.StandInQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries.Visibility
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  require Logger

  # Bound at compile time from the module that owns the column's vocabulary, so
  # a rename cannot leave a stale literal behind in a `where` clause that would
  # then silently match nothing.
  @role_busy_only EventRole.busy_only()
  @role_display_only EventRole.display_only()
  # What decides when an event blocks.
  @blocking_fields ~w(start_at end_at start_date end_date transparency)a
  @sync_state_synced "synced"
  @sync_state_locally_deleted "locally_deleted"

  # The states a series' stand-in row may be dropped in once its occurrences
  # arrive (`delete_series_stand_ins/2`).
  @stand_in_states ["synced", "locally_created"]

  # The columns a dashboard edit may change on a cached row: what a user can
  # edit on an event (free/busy included), plus the video room an edit can
  # attach to it.
  @local_edit_fields ~w(summary description location start_at end_at all_day start_date end_date
                        reminders recurrence_rule colour attendees transparency video_link
                        video_integration_id timezone)a

  @doc """
  Returns all cached events for the given integration IDs within a time range.

  Events are included if they overlap with the [range_start, range_end] window.
  Both timed events (start_at/end_at) and all-day events (start_date/end_date)
  are checked for overlap. Results are ordered by start time ascending.

  This is the **display** read: it feeds the dashboard grid, the reminder
  scan and the cache-population guards, so `busy_only` rows are excluded.
  Those rows are opaque busy time carrying no identity — no subject, no
  location, no provider event id — and rendering one would put a nameless
  block on the grid next to the item row describing the very same meeting.
  Availability reads `CalendarEventQueries.in_range/2` instead, which excludes
  the other side. Every provider but Exchange writes only `both` rows, so
  neither filter changes what they return.

  A row the organiser has deleted is also excluded, even while the delete is
  still queued for the server: the flash says the event is gone and will be
  retried, so leaving it drawn contradicts it. Availability deliberately keeps
  counting the row until the delete lands, because the event is still on the
  server and the slot is not free yet.

  ## Options

  - `:limit` — maximum number of rows to return (default: unbounded). Since
    results are ordered ascending by start time, the earliest-starting events
    in the range are the ones kept when a limit is applied.
  """
  @spec list_for_range([integer()], DateTime.t(), DateTime.t(), keyword()) :: [
          ProviderCalendarEventSchema.t()
        ]
  def list_for_range(integration_ids, range_start, range_end, opts \\ [])

  def list_for_range([], _range_start, _range_end, _opts), do: []

  def list_for_range(integration_ids, range_start, range_end, opts) do
    limit = Keyword.get(opts, :limit)

    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id in ^integration_ids)
    |> where([e], e.role != ^@role_busy_only)
    |> where([e], e.sync_state != ^@sync_state_locally_deleted)
    |> where_overlapping_range(range_start, range_end)
    |> order_by([e], asc: coalesce(e.start_at, type(e.start_date, :utc_datetime_usec)))
    |> maybe_limit(limit)
    |> Repo.all()
  end

  defp maybe_limit(query, nil), do: query
  defp maybe_limit(query, limit), do: limit(query, ^limit)

  @upcoming_reminder_limit 200

  @doc """
  Returns upcoming *timed* cached events for the given integration IDs whose
  start falls in `[now, window_end)`, ordered by start time and capped.

  Only timed events are returned — all-day events have no meaningful clock time
  to fire a desktop reminder against. Cancelled events and invitations the
  account holder declined are left out: nobody is to be reminded of a meeting
  they are not attending. Busy time with nothing to show
  (`busy_only` rows) is left out, as on the grid, so it never takes a place
  under the limit. Reminder filtering (events that actually
  carry reminders) is done by the caller after normalisation.

  ## Options

  - `:limit`: maximum number of rows to return (default #{@upcoming_reminder_limit}).
  - `:visibility_rules`: a map of `integration_id => Selection.visibility_rule/0`
    (see `Tymeslot.Integrations.Calendar.Selection.visibility_rules/1`), applied
    as a `where` clause so a deselected calendar's rows never occupy a limit
    slot a real match could have used. Omitted or `%{}` returns every row
    regardless of selection, matching the pre-selection behaviour.
  """
  @spec list_upcoming_timed([integer()], DateTime.t(), DateTime.t(), keyword()) :: [
          ProviderCalendarEventSchema.t()
        ]
  def list_upcoming_timed(integration_ids, now, window_end, opts \\ [])

  def list_upcoming_timed([], _now, _window_end, _opts), do: []

  def list_upcoming_timed(integration_ids, now, window_end, opts) do
    limit = Keyword.get(opts, :limit, @upcoming_reminder_limit)
    rules = Keyword.get(opts, :visibility_rules, %{})

    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id in ^integration_ids)
    |> where([e], e.role != ^@role_busy_only)
    |> where([e], is_nil(e.status) or e.status not in ["cancelled", "declined"])
    |> where([e], e.all_day == false and not is_nil(e.start_at))
    |> where([e], e.start_at >= ^now and e.start_at < ^window_end)
    |> where([e], ^Visibility.dynamic_for(rules))
    |> order_by([e], asc: e.start_at, asc: e.id)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Upserts a list of event attribute maps.

  On conflict by (calendar_integration_id, uid) all mutable fields are updated.
  The `id` and `inserted_at` columns are never touched. A row holding a local
  change still waiting for the server keeps its content too, and only records
  that the event was seen.

  A row already cached keeps its own value of the columns `keep` names.

  `insert_all` runs no changeset, so an entry whose timing is incomplete for
  its kind (`ProviderCalendarEventSchema.timing_complete?/1`) is left out
  here and logged:
  the sync paths have already refused such events, and the dashboard's own
  writers must not store one either.
  """
  # Rows are inserted in chunks so a single `insert_all` never exceeds
  # PostgreSQL's 65,535 bind-parameter limit. The schema has ~30 insertable
  # columns, so a busy calendar's initial sync (Google requests up to 2,500
  # events per page) would otherwise blow the limit in one statement.
  @upsert_chunk_size 1000

  @spec upsert_batch([map()], [atom()]) :: {:ok, non_neg_integer()}
  def upsert_batch(events_attrs, keep \\ [])
  def upsert_batch([], _keep), do: {:ok, 0}

  def upsert_batch(events_attrs, keep) do
    now = DateTime.utc_now(:microsecond)

    # Deduplicate by the conflict key before inserting. Recurring instances each
    # carry their own uid (Google's are stamped with their original start), so
    # this is only a guard against a response repeating one event. PostgreSQL
    # rejects an ON CONFLICT DO UPDATE that targets the same row twice in one
    # command, so we keep the last entry per (calendar_integration_id, uid).
    count =
      events_attrs
      # `all_day` is optional to callers, as the column's default is false.
      |> Enum.map(&Map.put_new(&1, :all_day, false))
      |> Enum.filter(&timing_valid?/1)
      |> Enum.map(fn attrs ->
        attrs
        |> Map.put_new(:inserted_at, now)
        |> Map.put(:updated_at, now)
      end)
      |> Enum.reduce(%{}, fn entry, acc ->
        Map.put(acc, {entry.calendar_integration_id, entry.uid}, entry)
      end)
      |> Map.values()
      |> Enum.chunk_every(@upsert_chunk_size)
      |> Enum.reduce(0, fn chunk, acc -> acc + upsert_chunk(chunk, keep) end)

    {:ok, count}
  end

  defp timing_valid?(attrs) do
    complete? = ProviderCalendarEventSchema.timing_complete?(attrs)

    unless complete? do
      Logger.warning("Not caching a calendar event with incomplete timing",
        calendar_integration_id: attrs[:calendar_integration_id],
        all_day: attrs[:all_day]
      )
    end

    complete?
  end

  defp upsert_chunk(entries, keep) do
    {written, _rows} =
      Repo.insert_all(
        ProviderCalendarEventSchema,
        entries,
        on_conflict: replace_unless_pending(replace_fields() -- keep),
        conflict_target: [:calendar_integration_id, :uid]
      )

    raise_tymeslot_ownership(entries)

    written + confirm_pending(entries)
  end

  # A row holding a local change the server has not taken yet (`sync_state`)
  # keeps that change in its content columns, so what the server returned must
  # not be written over them: the replay would send the server's own values
  # back and count as success. Its ETag and document stay with the content; a
  # replay under an old ETag is refused and re-reads the event
  # (`CalDAV.Events.update_calendar_event/5`).
  defp replace_unless_pending(fields) do
    replaced =
      for field <- fields do
        {field, dynamic([_e], fragment("EXCLUDED.?", identifier(^Atom.to_string(field))))}
      end

    from(e in ProviderCalendarEventSchema,
      where: e.sync_state == ^@sync_state_synced,
      update: [set: ^replaced]
    )
  end

  # The event was returned all the same, so it is confirmed and not missing.
  # `updated_at` stays, as the queue replays in its order and takes a row
  # whose `updated_at` moved for changed.
  defp confirm_pending(entries) do
    entries
    |> Enum.group_by(& &1.calendar_integration_id)
    |> Enum.reduce(0, fn {integration_id, entries}, total ->
      synced_at = entries |> Enum.map(& &1.synced_at) |> Enum.max(DateTime)

      {count, _rows} =
        ProviderCalendarEventSchema
        |> where([e], e.calendar_integration_id == ^integration_id)
        |> where([e], e.uid in ^Enum.map(entries, & &1.uid))
        |> where([e], e.sync_state != ^@sync_state_synced)
        |> Repo.update_all(set: [synced_at: synced_at, missing_since: nil])

      total + count
    end)
  end

  # `replace_fields/0` omits `:created_by_tymeslot`, so the upsert above sets it
  # on a fresh insert and leaves it alone on conflict — which is what stops a
  # sync clearing it, but also stops one ever raising it on a row that already
  # exists, and past a calendar's first read every row does. Hence a statement
  # of its own, here rather than in each caller, so "may raise, may never
  # clear" is a property of the write that no caller can get half right. The
  # uid list is bounded by the chunk, and usually empty: a calendar holds far
  # more foreign events than Tymeslot bookings.
  defp raise_tymeslot_ownership(entries) do
    entries
    |> Enum.filter(&Map.get(&1, :created_by_tymeslot))
    |> Enum.group_by(& &1.calendar_integration_id, & &1.uid)
    |> Enum.each(fn {integration_id, uids} ->
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^integration_id and e.uid in ^uids)
      |> where([e], not e.created_by_tymeslot)
      |> Repo.update_all(set: [created_by_tymeslot: true])
    end)
  end

  @doc """
  Returns `{uid, provider_event_id}` of cached events for the given integration
  within a time window, filtered to events synced before the given cutoff.

  When `calendar_path` is provided, only events whose `provider_event_id` starts
  with that path are returned. This scopes deletion detection to a single calendar
  within a multi-calendar integration.
  """
  @spec list_refs_in_range(integer(), DateTime.t(), DateTime.t(), DateTime.t(), String.t() | nil) ::
          [{String.t(), String.t() | nil}]
  def list_refs_in_range(
        calendar_integration_id,
        range_start,
        range_end,
        synced_before,
        calendar_path \\ nil
      ) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where_overlapping_range(range_start, range_end)
    |> where([e], e.synced_at < ^synced_before)
    |> maybe_filter_calendar_path(calendar_path)
    |> select([e], {e.uid, e.provider_event_id})
    |> Repo.all()
  end

  @doc """
  Returns `{uid, provider_event_id}` of every cached event of the integration
  that has a `provider_event_id`, whatever its dates.
  """
  @spec list_refs(integer()) :: [{String.t(), String.t()}]
  def list_refs(calendar_integration_id) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], not is_nil(e.provider_event_id))
    |> select([e], {e.uid, e.provider_event_id})
    |> Repo.all()
  end

  @doc """
  Records that a sync found the cached events `uids` missing and kept their
  rows, on those not recorded so already. An upsert clears it.
  """
  @spec mark_missing(integer(), [String.t()], DateTime.t()) :: :ok
  def mark_missing(_calendar_integration_id, [], _now), do: :ok

  def mark_missing(calendar_integration_id, uids, now) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], e.uid in ^uids and is_nil(e.missing_since))
    |> Repo.update_all(set: [missing_since: now])

    :ok
  end

  @doc """
  When the first of the cached events `uids` was recorded missing
  (`mark_missing/3`), or `nil` when none is.
  """
  @spec min_missing_since_for_uids(integer(), [String.t()]) :: DateTime.t() | nil
  def min_missing_since_for_uids(calendar_integration_id, uids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], e.uid in ^uids)
    |> select([e], min(e.missing_since))
    |> Repo.one()
  end

  @doc """
  Applies a where clause filtering events that overlap the given DateTime range,
  `[range_start, range_end)`. A zero-length timed event overlaps it when it
  starts inside it, including at `range_start` exactly, which a strict
  `end_at > range_start` alone would leave out.
  """
  @spec where_overlapping_range(Ecto.Query.t(), DateTime.t(), DateTime.t()) :: Ecto.Query.t()
  def where_overlapping_range(query, range_start, range_end) do
    range_start_date = DateTime.to_date(range_start)
    range_end_date = DateTime.to_date(range_end)

    where(
      query,
      [e],
      (e.all_day == false and e.start_at < ^range_end and
         (e.end_at > ^range_start or e.start_at >= ^range_start)) or
        (e.all_day == true and e.start_date <= ^range_end_date and e.end_date > ^range_start_date)
    )
  end

  defp maybe_filter_calendar_path(query, nil), do: query

  defp maybe_filter_calendar_path(query, calendar_path) do
    escaped = String.replace(calendar_path, ~r/[\\%_]/, "\\\\\\0")
    prefix = escaped <> "%"
    where(query, [e], like(e.provider_event_id, ^prefix))
  end

  @doc "Fetches a single cached event by its primary key."
  @spec fetch(integer()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, :not_found}
  def fetch(id) when is_integer(id) do
    case Repo.get(ProviderCalendarEventSchema, id) do
      nil -> {:error, :not_found}
      event -> {:ok, event}
    end
  end

  @doc """
  Writes a new attendee-notification baseline for an event, updating both the
  serialised `last_notified_state` snapshot and `ical_sequence` atomically.
  """
  @spec update_notification_baseline(ProviderCalendarEventSchema.t(), map(), non_neg_integer()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, Changeset.t()}
  def update_notification_baseline(%ProviderCalendarEventSchema{} = event, state, sequence)
      when is_map(state) and is_integer(sequence) do
    event
    |> Changeset.change(last_notified_state: state, ical_sequence: sequence)
    |> Repo.update()
  end

  # The class of the advisory lock an event's guests are told of it under
  # (`lock_guest_notices/2`). Arbitrary but must stay stable.
  @guest_notices_lock_class 715_006

  @doc """
  Takes the lock the guests of the event `uid` are told of it under, for the
  rest of the current transaction. Not the event's row lock: a notice locks the
  series' entries, and through them the integration, before that row, and one
  that held the row first could deadlock with another notice or with the
  integration's deletion. Re-entrant within the transaction.
  """
  @spec lock_guest_notices(integer(), String.t()) :: :ok
  def lock_guest_notices(calendar_integration_id, uid) do
    Repo.query!("SELECT pg_advisory_xact_lock($1, hashtext($2))", [
      @guest_notices_lock_class,
      "#{calendar_integration_id}:#{uid}"
    ])

    :ok
  end

  @doc """
  The `last_notified_state` and `ical_sequence` stored for the cached event
  with the id `id`, or `nil` when the row is gone.
  """
  @spec notification_baseline(integer()) ::
          %{last_notified_state: map(), ical_sequence: non_neg_integer()} | nil
  def notification_baseline(id) when is_integer(id) do
    ProviderCalendarEventSchema
    |> where([e], e.id == ^id)
    |> select([e], map(e, [:last_notified_state, :ical_sequence]))
    |> Repo.one()
  end

  @doc """
  Replaces the `last_notified_state` of the cached event with the id `id`,
  leaving its `ical_sequence` alone. Does nothing when the row is gone.
  """
  @spec put_last_notified_state(integer(), map()) :: :ok
  def put_last_notified_state(id, state) when is_integer(id) and is_map(state) do
    ProviderCalendarEventSchema
    |> where([e], e.id == ^id)
    |> Repo.update_all(set: [last_notified_state: state, updated_at: DateTime.utc_now()])

    :ok
  end

  @doc "Fetches a single cached event by integration ID and UID."
  @spec get_by_uid(integer(), String.t()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, :not_found}
  def get_by_uid(calendar_integration_id, uid) do
    case Repo.get_by(ProviderCalendarEventSchema,
           calendar_integration_id: calendar_integration_id,
           uid: uid
         ) do
      nil -> {:error, :not_found}
      event -> {:ok, event}
    end
  end

  @doc """
  Fetches the cached event linked to any of `identifiers`, which is the
  identifier list of a meeting or event as `Tymeslot.Meetings.CalendarEventLink`
  defines it.

  Matches `uid` *or* `provider_event_id`, because which of the two carries the
  link depends on the provider family: Google and Outlook agree with the
  meeting on `provider_event_id` while their cached `uid` is the provider's own
  iCalUID (stamped with its original start for a Google recurring instance),
  and the CalDAV family is the mirror image, keeping the mapping in
  `uid` and an href in `provider_event_id`. Testing one column alone therefore
  matches nothing for half the providers — see that module for the full rule.

  Unlike `get_by_uid/2` this cannot rest on a unique index: only
  `(calendar_integration_id, uid)` is unique, and an event's
  `provider_event_id` is not (every expanded occurrence of a recurring series
  shares its parent's). So it takes the first row rather than raising on a
  second, ordered by `id` so the choice is at least deterministic.
  """
  @spec get_by_identifiers(integer() | nil, [String.t()]) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, :not_found}
  def get_by_identifiers(_calendar_integration_id, []), do: {:error, :not_found}

  # Every cached row belongs to an integration, so a meeting without one has
  # nothing cached to find.
  def get_by_identifiers(nil, _identifiers), do: {:error, :not_found}

  def get_by_identifiers(calendar_integration_id, identifiers) when is_list(identifiers) do
    query =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^calendar_integration_id)
      |> where([e], e.uid in ^identifiers or e.provider_event_id in ^identifiers)
      |> order_by([e], asc: e.id)
      |> limit(1)

    case Repo.one(query) do
      nil -> {:error, :not_found}
      event -> {:ok, event}
    end
  end

  @doc """
  Writes through the timing/content fields Tymeslot itself just pushed to the
  provider onto the matching cache row.

  Used by `Tymeslot.Meetings.CalendarEventSync.update/2` after a successful
  *outbound* push (e.g. a reschedule), so the calendar-view grid — which
  prefers a linked cache row over the live meeting — doesn't keep showing
  the pre-update time until the next inbound sync cycle happens to reconcile
  it. Limited to the handful of fields Tymeslot actually knows it just
  wrote, `provider_metadata` among them only for a write that changed a
  Google event's conference; everything else on the row (etag, the offline
  sync-queue bookkeeping columns, ...) is left untouched for a real inbound
  sync to reconcile, matching `update_notification_baseline/3`'s narrow
  targeted-update pattern rather than `upsert_batch/1`'s full-row replace.

  `timezone` is not among the castable fields on purpose: what the outbound
  push carries there is the booker's display zone rather than the event's own
  TZID, so writing it would put a value on the row that no provider reports
  back. The caller documents the rest of the field choice.
  """
  @spec update_after_outbound_push(ProviderCalendarEventSchema.t(), map()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, Changeset.t()}
  def update_after_outbound_push(%ProviderCalendarEventSchema{} = event, attrs) do
    event
    |> Changeset.cast(attrs, [
      :start_at,
      :end_at,
      :summary,
      :description,
      :location,
      :status,
      :transparency,
      :provider_metadata
    ])
    |> ProviderCalendarEventSchema.validate_timing()
    |> Repo.update()
  end

  @doc """
  Clears the cached colour of the event `uid` on `integration_id`, for a
  colour the organiser has just taken off it (its write-back is queued), so
  the calendar shows the calendar's colour without waiting for a sync.
  """
  @spec clear_colour(pos_integer(), String.t()) :: :ok
  def clear_colour(integration_id, uid) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^integration_id and e.uid == ^uid)
    |> Repo.update_all(set: [colour: nil])

    :ok
  end

  @doc """
  Writes a dashboard edit Tymeslot has just pushed to the provider onto the
  cached row, touching only the columns a user can edit (#{Enum.map_join(@local_edit_fields, ", ", &"`#{&1}`")}).

  Unlike `upsert_batch/1`'s full-row replace, everything the provider owns
  (`etag`, `raw_ical`, `recurring_event_id`, `organiser`, ...) keeps its
  value until the next inbound sync. Keys outside that list are ignored.

  A `display_only` row given a new time or free/busy is filed as a stand-in,
  to block by itself until a sync has read the change (`StandInQueries.role/1`).
  """
  @spec apply_local_edit(integer(), String.t(), map()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, :not_found | Changeset.t()}
  def apply_local_edit(calendar_integration_id, uid, attrs) when is_map(attrs) do
    with {:ok, event} <- get_by_uid(calendar_integration_id, uid) do
      event
      |> Changeset.cast(attrs, @local_edit_fields)
      |> ProviderCalendarEventSchema.validate_timing()
      |> Changeset.foreign_key_constraint(:video_integration_id)
      |> put_written_show_as(event)
      |> put_blocking_role(event)
      |> Repo.update()
    end
  end

  defp put_blocking_role(changeset, %{role: @role_display_only} = event) do
    if Enum.any?(@blocking_fields, &Changeset.changed?(changeset, &1)),
      do: Changeset.put_change(changeset, :role, StandInQueries.role(event)),
      else: changeset
  end

  defp put_blocking_role(changeset, _event), do: changeset

  # A changed free/busy replaces the provider's own state kept in the row's
  # `provider_metadata["showAs"]` (Outlook), so a later edit does not write the
  # old one back (`Tymeslot.CalendarGrid.ProviderPayload.put_show_as/3`).
  defp put_written_show_as(changeset, %{provider_metadata: %{"showAs" => _show_as} = metadata}) do
    case Changeset.get_change(changeset, :transparency) do
      "transparent" ->
        Changeset.put_change(changeset, :provider_metadata, %{metadata | "showAs" => "free"})

      "opaque" ->
        Changeset.put_change(changeset, :provider_metadata, %{metadata | "showAs" => "busy"})

      _unchanged ->
        changeset
    end
  end

  defp put_written_show_as(changeset, _event), do: changeset

  @doc """
  Deletes a single event identified by its integration and uid.

  Returns `{:ok, :deleted}` if a row was removed, `{:ok, :not_found}` if nothing matched.

  Like every delete in this module, it is for an event that is gone (see
  "Deleting rows" in the moduledoc), so it takes the event's bookability
  choice with it.
  """
  @spec delete_by_uid(integer(), String.t()) :: {:ok, :deleted | :not_found}
  def delete_by_uid(calendar_integration_id, uid) do
    case delete_rows(calendar_integration_id, dynamic([e], e.uid == ^uid)) do
      0 -> {:ok, :not_found}
      _count -> {:ok, :deleted}
    end
  end

  @doc """
  Deletes the cached row `event`, as `delete_by_uid/2` does, unless it was
  written to since it was read.
  """
  @spec delete_unchanged(ProviderCalendarEventSchema.t()) :: {:ok, :deleted | :not_found}
  def delete_unchanged(%ProviderCalendarEventSchema{id: id, updated_at: updated_at} = event) do
    condition = dynamic([e], e.id == ^id and e.updated_at == ^updated_at)

    case delete_rows(event.calendar_integration_id, condition) do
      0 -> {:ok, :not_found}
      _count -> {:ok, :deleted}
    end
  end

  @doc """
  Bulk-deletes events for the integration whose uid is in `uids`. Returns the
  number of rows deleted.
  """
  @spec delete_by_uids(integer(), [String.t()]) :: non_neg_integer()
  def delete_by_uids(calendar_integration_id, uids),
    do: delete_where_in(calendar_integration_id, :uid, uids)

  @doc """
  Bulk-deletes the rows cached under the CalDAV series UIDs `series_uids`
  that a sync has caught up with: synced rows, and queued creates (an
  occurrence arriving from the server proves the create landed). A row with
  a queued edit or delete is kept, so the local change still reaches the
  server. Returns the number of rows deleted.
  """
  @spec delete_series_stand_ins(integer(), [String.t()]) :: non_neg_integer()
  def delete_series_stand_ins(calendar_integration_id, series_uids) do
    series_uids
    |> Enum.chunk_every(@upsert_chunk_size)
    |> Enum.reduce(0, fn chunk, total ->
      condition = dynamic([e], e.uid in ^chunk and e.sync_state in ^@stand_in_states)
      total + delete_rows(calendar_integration_id, condition)
    end)
  end

  @doc """
  Bulk-deletes events for the integration whose recurring_event_id is in
  `series_ids`: the cached occurrences of those series. Returns the number of
  rows deleted.
  """
  @spec delete_by_recurring_event_ids(integer(), [String.t()]) :: non_neg_integer()
  def delete_by_recurring_event_ids(calendar_integration_id, series_ids),
    do: delete_where_in(calendar_integration_id, :recurring_event_id, series_ids)

  @doc """
  Bulk-deletes events for the integration whose provider_event_id is in
  `provider_event_ids`. Returns the number of rows deleted.
  """
  @spec delete_by_provider_event_ids(integer(), [String.t()]) :: non_neg_integer()
  def delete_by_provider_event_ids(calendar_integration_id, provider_event_ids),
    do: delete_where_in(calendar_integration_id, :provider_event_id, provider_event_ids)

  # Chunked so a single statement never exceeds PostgreSQL's 65,535
  # bind-parameter limit.
  defp delete_where_in(_calendar_integration_id, _field, []), do: 0

  defp delete_where_in(calendar_integration_id, field, values) do
    values
    |> Enum.chunk_every(@upsert_chunk_size)
    |> Enum.reduce(0, fn chunk, total ->
      total + delete_rows(calendar_integration_id, dynamic([e], field(e, ^field) in ^chunk))
    end)
  end

  # Deletes the integration's rows matching `condition`, then the
  # bookability choices that no remaining row carries, and returns the
  # number of rows deleted. In the caller's transaction when there is one,
  # so a sync that rolls back keeps the choices too.
  defp delete_rows(calendar_integration_id, condition) do
    {count, uids} =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^calendar_integration_id)
      |> where(^condition)
      |> select([e], e.uid)
      |> Repo.delete_all()

    BookabilityOverrideQueries.delete_orphaned(calendar_integration_id, uids)
    count
  end

  # Fields updated on conflict — everything except the surrogate key, inserted_at,
  # the identity fields :provider and :provider_calendar_id (set at insert time from
  # the integration and must never be overwritten with EXCLUDED values from partial
  # cache-update maps that may omit them), Tymeslot-owned fields that are written
  # independently of provider data (:ical_sequence, :last_notified_state,
  # :video_link, :video_integration_id), and the offline write queue columns
  # (:sync_state, :sync_attempts, :sync_last_attempt_at, :sync_last_error,
  # :sync_deferred_since) which belong to the queue alone. A row holding a
  # queued change has none of these replaced (`replace_unless_pending/1`).
  #
  # :created_by_tymeslot is excluded so a sync can never clear it: the ownership
  # lookup can miss (a meeting outside the queried window), and that false must
  # not retract the flag `CalDAV.QueueWiring` raised when Tymeslot wrote the
  # event. `raise_tymeslot_ownership/1` supplies the raising half.
  #
  # :role is excluded for the same reason as :provider: it is insert-time
  # identity. `Sync` gives every row it writes a role, and an upsert must not
  # move a row already cached from one read path to the other, nor an update
  # that omits the role re-file it as the default.
  @doc """
  The columns a server-sourced upsert is allowed to overwrite on an existing
  row. Public because `CalDAV.QueueQueries` extends it for a queue entry, which
  declares a new *local* intent and so may write the bookkeeping columns this
  list withholds. Nothing else should need it.
  """
  @spec replace_fields() :: [atom()]
  def replace_fields do
    [
      :provider_event_id,
      :summary,
      :description,
      :location,
      :visibility,
      :colour,
      :all_day,
      :start_date,
      :end_date,
      :start_at,
      :end_at,
      :timezone,
      :transparency,
      :status,
      :organiser,
      :attendees,
      :recurrence_rule,
      :recurrence_exceptions,
      :recurring_event_id,
      :attachments,
      :links,
      :reminders,
      :etag,
      :synced_at,
      :missing_since,
      :provider_updated_at,
      :provider_metadata,
      :raw_ical,
      :updated_at
    ]
  end
end
