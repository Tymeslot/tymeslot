defmodule Tymeslot.Integrations.Calendar.CalDAV.QueueQueries do
  @moduledoc """
  Persistence for the CalDAV offline write queue.

  A cache row carries the ordinary provider columns *and* a small set of
  bookkeeping columns (`sync_state`, `sync_attempts`, `sync_last_attempt_at`,
  `sync_last_error`, `sync_deferred_since`, `sync_reminders_changed`,
  `sync_cancels_booking`) recording a local change that has not yet reached the
  server. Those columns have their own lifecycle: they are written when
  Tymeslot declares a local intent, read back by `OfflineQueue.flush/2` at the
  start of each sync cycle, and cleared when the replay succeeds. That is a
  different concern from caching what a provider returned, and it is used by
  `CalDAV.OfflineQueue` and `CalDAV.QueueWiring` alone, so it lives here rather
  than in `ProviderCalendarEventQueries`.

  Both modules write the same table, but not the same way. A server-sourced
  sync replaces the fixed set of content columns
  `ProviderCalendarEventQueries.replace_fields/0` names, because it has just
  read the whole event. A queue tag has not: it knows only the fields the local
  change carried, so it replaces exactly those and leaves the rest of the row
  alone. See `upsert_queue_entry/1`.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  # Columns that identify the row rather than describe it, and so are written
  # once at insert and never replaced. `:uid` and `:calendar_integration_id`
  # are the conflict target. `:provider` and `:provider_calendar_id` are
  # insert-time identity for the reason `ProviderCalendarEventQueries`
  # withholds them: a queue tag only knows the integration's first configured
  # path, which is not the collection an event on any other calendar lives in.
  @identity_fields [
    :uid,
    :calendar_integration_id,
    :provider,
    :provider_calendar_id,
    :inserted_at
  ]

  @doc """
  Upserts a row to tag it for the offline write queue.

  **Replaces exactly the columns `attrs` carries.** `{:replace, …}` on an
  upsert replaces with `EXCLUDED`, which for a column the insert omits is
  NULL — so a replace list naming more columns than the write supplies is a
  list of columns the write silently blanks, such as the `etag`,
  `provider_event_id` and `raw_ical` of a row tagged for a queued delete.

  Deriving the list from the attrs makes that impossible: a field the caller did
  not supply is not in the list, so the existing value stands.
  `CalDAV.QueueWiring` is the only caller, and it supplies a field only when the
  local change actually carried one.

  An update (`"locally_modified"`) of a row still waiting to be created joins
  the create: the row takes the new content and stays `"locally_created"`,
  since the server holds no event an update could change. Any other state
  replaces the row's own, so a delete still overrides a waiting create.

  Regular server-sourced upserts go through
  `ProviderCalendarEventQueries.upsert_batch/1`, which deliberately protects
  the queue-tracking columns to avoid clobbering pending local changes with a
  fresh server-view sync.

  Returns `{:ok, 1}` on success.
  """
  @spec upsert_queue_entry(map()) :: {:ok, 1}
  def upsert_queue_entry(attrs) when is_map(attrs) do
    now = DateTime.utc_now(:microsecond)

    entry =
      attrs
      |> Map.put_new(:inserted_at, now)
      |> Map.put(:updated_at, now)

    {1, _rows} =
      Repo.insert_all(
        ProviderCalendarEventSchema,
        [entry],
        on_conflict: on_conflict(entry),
        conflict_target: [:calendar_integration_id, :uid]
      )

    {:ok, 1}
  end

  @doc """
  Lists cache rows with a pending local change for the given integration.

  Used by `OfflineQueue.flush/2` at the start of each sync cycle to
  replay local creates / updates / deletes against the remote server
  before pulling remote changes.

  Returned in ascending `updated_at` order so the oldest pending change
  is replayed first — preserves FIFO semantics across edits to the same
  cached row. At most `limit` rows, leaving out those that have already
  failed `max_attempts` times.
  """
  @spec list_pending(integer(), pos_integer(), pos_integer()) :: [ProviderCalendarEventSchema.t()]
  def list_pending(calendar_integration_id, limit, max_attempts) do
    max_attempts
    |> pending()
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> order_by([e], asc: e.updated_at)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  The row `id` as it stands now, when it still holds a change to replay (see
  `list_pending/3`), read just before its replay: the rows replayed ahead of
  it can take minutes, in which it may have been written directly, changed
  again or deleted.
  """
  @spec get_pending(integer(), pos_integer()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, :not_found}
  def get_pending(id, max_attempts) do
    case max_attempts |> pending() |> where([e], e.id == ^id) |> Repo.one() do
      nil -> {:error, :not_found}
      row -> {:ok, row}
    end
  end

  defp pending(max_attempts) do
    from(e in ProviderCalendarEventSchema,
      where: e.sync_state != "synced" and e.sync_attempts < ^max_attempts
    )
  end

  @doc """
  The queued changes of `user_id`'s integrations that have failed
  `max_attempts` counted times and are no longer replayed, by integration:
  how many there are, and the failure most recently recorded on one.

  Keyed on the attempt count, not on `sync_last_error`: a change still being
  retried carries an error too.
  """
  @spec stuck_by_integration(pos_integer(), pos_integer()) :: %{
          pos_integer() => %{count: pos_integer(), last_error: String.t() | nil}
        }
  def stuck_by_integration(user_id, max_attempts) do
    ProviderCalendarEventSchema
    |> join(:inner, [e], i in CalendarIntegrationSchema, on: i.id == e.calendar_integration_id)
    |> where([_e, i], i.user_id == ^user_id)
    |> where_stuck(max_attempts)
    |> group_by([e], e.calendar_integration_id)
    |> select([e], {
      e.calendar_integration_id,
      %{
        count: count(e.id),
        last_error:
          fragment(
            "(array_agg(? ORDER BY ? DESC) FILTER (WHERE ? IS NOT NULL))[1]",
            e.sync_last_error,
            e.sync_last_attempt_at,
            e.sync_last_error
          )
      }
    })
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Returns the stuck changes of `calendar_integration_id` (see
  `stuck_by_integration/2`) to the queue: their attempt count and deferral
  clock start again, so the next flush replays them. Answers how many.
  """
  @spec release_stuck(pos_integer(), pos_integer()) :: non_neg_integer()
  def release_stuck(calendar_integration_id, max_attempts) do
    {count, _rows} =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^calendar_integration_id)
      |> where_stuck(max_attempts)
      |> Repo.update_all(set: [sync_attempts: 0, sync_deferred_since: nil])

    count
  end

  defp where_stuck(query, max_attempts) do
    query
    |> where([e], e.sync_state != "synced")
    |> where([e], e.sync_attempts >= ^max_attempts)
  end

  @doc """
  Has the delete queued for the event `uid`, if any, no longer cancel the
  booking (`sync_cancels_booking`). The delete itself stays queued.
  """
  @spec withdraw_cancellation(integer(), String.t()) :: :ok
  def withdraw_cancellation(calendar_integration_id, uid) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id and e.uid == ^uid)
    |> where([e], e.sync_cancels_booking)
    |> Repo.update_all(set: [sync_cancels_booking: false])

    :ok
  end

  @doc "Whether `row`, as it stands now, holds a delete that cancels its booking."
  @spec cancels_booking?(ProviderCalendarEventSchema.t()) :: boolean()
  def cancels_booking?(%ProviderCalendarEventSchema{id: id}),
    do:
      Repo.exists?(
        from(e in ProviderCalendarEventSchema, where: e.id == ^id and e.sync_cancels_booking)
      )

  @doc """
  Marks the cache row of an event just written directly to the server as
  synced, whatever change it held: the direct write is the newer one.

  Clears `sync_state`, resets `sync_attempts`, records the attempt time,
  and optionally updates the persisted `etag` with the value the server
  returned on the successful write.

  Returns `{:ok, :updated}` if the row existed; `{:ok, :not_found}`
  if no row matched.
  """
  @spec mark_synced(integer(), String.t(), String.t() | nil) ::
          {:ok, :updated | :not_found}
  def mark_synced(calendar_integration_id, uid, new_etag) do
    {count, _rows} =
      ProviderCalendarEventSchema
      |> where(
        [e],
        e.calendar_integration_id == ^calendar_integration_id and e.uid == ^uid
      )
      |> Repo.update_all(set: synced_fields(new_etag))

    if count > 0, do: {:ok, :updated}, else: {:ok, :not_found}
  end

  @doc """
  Marks `row` as synced once the change it holds has been replayed, as
  `mark_synced/3` does, but only while the row is still the one replayed.
  `{:ok, :superseded}` when it was changed or deleted meanwhile: the newer
  change stays queued for the next cycle.
  """
  @spec mark_replayed(ProviderCalendarEventSchema.t(), String.t() | nil) ::
          {:ok, :updated | :superseded}
  def mark_replayed(%ProviderCalendarEventSchema{} = row, new_etag) do
    {count, _rows} = row |> unchanged() |> Repo.update_all(set: synced_fields(new_etag))

    if count > 0, do: {:ok, :updated}, else: {:ok, :superseded}
  end

  # The row as it was read, or nothing once anything has written to it.
  defp unchanged(%ProviderCalendarEventSchema{id: id, updated_at: updated_at}) do
    from(e in ProviderCalendarEventSchema, where: e.id == ^id and e.updated_at == ^updated_at)
  end

  defp synced_fields(new_etag) do
    now = DateTime.utc_now(:microsecond)

    maybe_put_etag(
      [
        sync_state: "synced",
        sync_attempts: 0,
        sync_last_attempt_at: now,
        sync_last_error: nil,
        sync_deferred_since: nil,
        sync_reminders_changed: false,
        sync_cancels_booking: false,
        updated_at: now
      ],
      new_etag
    )
  end

  @doc """
  Records a failed replay attempt for the pending cache row `row`, unless it
  was changed since it was read: the failure says nothing about the newer
  change.

  Increments `sync_attempts`, stamps `sync_last_attempt_at`, and stores
  the formatted error in `sync_last_error`. The server answered, so a run
  of deferrals (`mark_sync_deferred/3`) is over. Does not change
  `sync_state` — the row stays in the queue and will be retried on
  the next sync cycle.
  """
  @spec mark_sync_failed(ProviderCalendarEventSchema.t(), String.t()) :: :ok
  def mark_sync_failed(%ProviderCalendarEventSchema{} = row, reason) when is_binary(reason) do
    now = DateTime.utc_now(:microsecond)

    row
    |> unchanged()
    |> Repo.update_all(
      inc: [sync_attempts: 1],
      set: [sync_last_attempt_at: now, sync_last_error: reason, sync_deferred_since: nil]
    )

    :ok
  end

  @doc """
  Records a replay attempt that never reached a server able to answer it, on
  the same condition as `mark_sync_failed/2`.

  Stamps `sync_last_attempt_at`, stores the formatted error in
  `sync_last_error`, and starts `sync_deferred_since` if this is the first
  deferral in a row. It leaves `sync_attempts` alone, since an outage says
  nothing about whether the server would accept the change, unless the row
  has been deferred without a break since before `count_before`: a change
  that has gone unanswered that long is not waiting out an outage, and
  counting it lets the cap end what would otherwise block the queue for
  good.
  """
  @spec mark_sync_deferred(ProviderCalendarEventSchema.t(), String.t(), DateTime.t()) :: :ok
  def mark_sync_deferred(
        %ProviderCalendarEventSchema{} = row,
        reason,
        %DateTime{} = count_before
      )
      when is_binary(reason) do
    now = DateTime.utc_now(:microsecond)

    row
    |> unchanged()
    |> update([e],
      set: [
        sync_last_attempt_at: ^now,
        sync_last_error: ^reason,
        sync_deferred_since: coalesce(e.sync_deferred_since, ^now),
        sync_attempts:
          e.sync_attempts +
            fragment(
              "CASE WHEN ? < ? THEN 1 ELSE 0 END",
              e.sync_deferred_since,
              type(^count_before, :utc_datetime_usec)
            )
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  defp maybe_put_etag(set, nil), do: set
  defp maybe_put_etag(set, etag) when is_binary(etag), do: Keyword.put(set, :etag, etag)

  defp on_conflict(%{sync_state: "locally_modified"} = entry) do
    replaced =
      for field <- replace_fields_for(entry), field != :sync_state do
        {field, dynamic([_e], fragment("EXCLUDED.?", identifier(^Atom.to_string(field))))}
      end

    state =
      dynamic(
        [e],
        fragment(
          "CASE WHEN ? = 'locally_created' THEN ? ELSE EXCLUDED.sync_state END",
          e.sync_state,
          e.sync_state
        )
      )

    from(e in ProviderCalendarEventSchema, update: [set: ^[{:sync_state, state} | replaced]])
  end

  defp on_conflict(entry), do: {:replace, replace_fields_for(entry)}

  defp replace_fields_for(entry) do
    entry |> Map.keys() |> Enum.reject(&(&1 in @identity_fields))
  end
end
