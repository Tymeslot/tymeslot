defmodule Tymeslot.Integrations.Calendar.IntegrationCacheQueries do
  @moduledoc """
  The lock every write to an integration's cached events takes, the bulk
  replacement a full refresh makes under it, and the cache's housekeeping.

  ## The integration cache lock

  A transaction-scoped advisory lock of class `2`
  (`@integration_cache_lock_class`), keyed on the calendar integration's id.
  It is taken, through `lock/1` or `under_lock/2`, by the writes that touch
  many of one integration's rows in more than one statement, or that insert
  rows beside rows they update:

    * a full refresh (`replace_cached_rows/4`), a delete-and-reinsert that is
      never seen half done;
    * a sync's upsert (`Tymeslot.Integrations.Calendar.Sync.upsert_cache/2`),
      which updates the rows it already has, inserts the new ones and hands
      a replaced series master's room on;
    * an Exchange sync taking over the rows the dashboard wrote ahead of it
      (`Exchange.StandInQueries.settle/2` and `adopt/2`);
    * a sync handing rows over to the uid their event now has
      (`FormerUidQueries.take_over/2` and `unite/2`);
    * the CalDAV reconciler's atomic upsert-and-delete, which then updates the
      meetings whose events it found deleted (nothing takes this lock while it
      holds a meeting row);
    * the cache's pruning (`prune_ended_before/1`,
      `prune_inactive_integrations/0`), one integration at a time, since a
      multi-row delete across the table could meet a reconciler's rows in
      the opposite order.

  Two of these on one integration never interleave.

  The other writers are single statements on rows they already know: the
  grid's edits and deletes of one event, the offline queue's per-row
  bookkeeping and `QueueQueries.release_stuck/2`, the meeting
  reconciliation's per-event updates, and the label rewrite
  `ProviderCalendarLabelQueries.relabel/4`. None of them holds one cached
  row while it waits on another row: an update or delete of rows that exist
  sets no foreign key, and the grid's insert of one new event takes its
  parents' key-share locks holding no row a deletion could be waiting for.
  So none can close a cycle with a deletion, and they take no lock.

  ## Lock order

  `provider_calendar_events` has two foreign keys, and a row written with
  either set takes a key-share lock on the row it names:

    * `calendar_integration_id` → `calendar_integrations` (`ON DELETE CASCADE`);
    * `video_integration_id` → `video_integrations` (`ON DELETE SET NULL`).
      A sync sets it when it hands a replaced series master's room to the
      series' occurrences (`ProviderCalendarSeriesQueries.put_video/5`).

  A deletion of either parent locks the parent row first and then reaches
  the event rows (by cascade or by nulling the column). A write that locked
  event rows first and the parent row second would deadlock against it, so
  `lock/1` takes, in this order and before any event row:

    1. the integration cache lock (advisory, class `2`, the integration id);
    2. the calendar integration row, `FOR KEY SHARE`;
    3. the owner's video integration rows, `FOR KEY SHARE`, in id order;

  and only then does the write touch `provider_calendar_events`.

  The paths that lock an integration row for themselves take it before
  touching event rows, so they either finish before a cache write gets its
  key-share locks or wait behind it:

    * deleting a calendar integration (`Calendar.Deletion`) takes the cache
      lock, then `PrimaryElection.under_lock/3`'s profile and integration
      rows, then cascades into the events;
    * deleting an account (`Auth.AccountDeletion`) takes the cache lock of
      every calendar integration the user has, in id order, before it locks
      or deletes the user row, whose cascade reaches the calendar and video
      integrations and from them the events;
    * deleting a video integration locks its row, then nulls the column on
      event rows; a cache write either holds the key-share lock already
      (the delete waits) or has not yet touched an event row;
    * a toggle, a pause, a reconnect and a change of primary lock the
      profile and integration rows (`PrimaryElection.under_lock/3`) and
      update the integration row, never an event row, and take no advisory
      lock: a cache write waits for them at step 2 while holding only step 1.

  A cache write that finds its integration gone at step 2 (deleted while it
  waited) answers `{:error, :integration_gone}` and writes nothing.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.BookabilityOverrideQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.ListedDateChoiceQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.RowBatches
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo

  @integration_cache_lock_class 2
  @roles EventRole.all()

  # Written by Tymeslot alone, never read from a provider. The id is among them
  # because a guest update waiting to be sent names its event by it.
  @local_fields ~w(id video_link video_integration_id ical_sequence last_notified_state)a

  @typedoc "Which of an integration's rows a full refresh replaces: all, or one role's."
  @type scope ::
          :all
          | {:role, String.t()}
          | {:calendar, String.t(), String.t()}
          | {:role_except_calendars, String.t(), [String.t()]}
          | {:calendars, [String.t()]}

  @doc """
  Takes the integration cache lock for `calendar_integration_id`, in the
  order the module doc gives. Call it inside a transaction, before the
  transaction touches any of the integration's cached rows; the locks are
  released when it ends. Taking it again in the same transaction is a no-op.
  """
  @spec lock(pos_integer()) :: :ok | {:error, :integration_gone}
  def lock(calendar_integration_id) do
    lock_cache_class(calendar_integration_id)

    owner =
      Repo.one(
        from(i in CalendarIntegrationSchema,
          where: i.id == ^calendar_integration_id,
          lock: "FOR KEY SHARE",
          select: i.user_id
        )
      )

    case owner do
      nil ->
        {:error, :integration_gone}

      user_id ->
        Repo.all(
          from(v in VideoIntegrationSchema,
            where: v.user_id == ^user_id,
            order_by: v.id,
            lock: "FOR KEY SHARE",
            select: v.id
          )
        )

        :ok
    end
  end

  @doc """
  Takes the advisory step of the integration cache lock alone, for each of
  `calendar_integration_ids` in id order: what a path that is about to lock
  or delete the integration rows itself takes first. Call it inside a
  transaction.
  """
  @spec lock_cache_class(pos_integer() | [pos_integer()]) :: :ok
  def lock_cache_class(ids) when is_list(ids) do
    ids |> Enum.uniq() |> Enum.sort() |> Enum.each(&lock_cache_class/1)
  end

  def lock_cache_class(calendar_integration_id) when is_integer(calendar_integration_id) do
    Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [
      @integration_cache_lock_class,
      calendar_integration_id
    ])

    :ok
  end

  @doc """
  Takes the advisory step of the integration cache lock for every calendar
  integration `user_id` has, in id order: what deleting the account takes
  before it locks or deletes the user row. Call it inside a transaction.
  """
  @spec lock_cache_class_for_user(pos_integer()) :: :ok
  def lock_cache_class_for_user(user_id) do
    from(i in CalendarIntegrationSchema, where: i.user_id == ^user_id, select: i.id)
    |> Repo.all()
    |> lock_cache_class()
  end

  @doc """
  Runs `fun` in a transaction holding the integration cache lock
  (`lock/1`), answering `{:ok, result}`, `{:error, :integration_gone}`, or
  `{:error, reason}` when `fun` calls `Repo.rollback/1`.
  """
  @spec under_lock(pos_integer(), (-> result)) :: {:ok, result} | {:error, term()}
        when result: term()
  def under_lock(calendar_integration_id, fun) do
    Repo.transaction(fn ->
      case lock(calendar_integration_id) do
        :ok -> fun.()
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Replaces the integration's cached rows in `scope` with `events_attrs`, in
  one transaction under the integration cache lock: the rows in scope are
  deleted and the new ones inserted, so a reader sees the old set or the new
  one, never neither.

  A full refresh is for a read that returns everything (a published feed).
  An integration with two read paths writing one role each (Exchange) must
  scope it to `{:role, role}`, or each path would delete the other's rows,
  and a read answering for one calendar alone (a CalDAV calendar shared as
  busy times only) to `{:calendar, provider_calendar_id, role}`.
  `{:role_except_calendars, role, provider_calendar_ids}` is the role's rows
  of every calendar but those named, and `{:calendars, provider_calendar_ids}`
  every row of the calendars named, whatever its role.

  A row put back keeps its id and the columns that are Tymeslot's own rather
  than the provider's (its video, what its guests were last told, whose event
  it is), as it would through an upsert.

  Options:

    * `:keep` - further columns a row put back keeps;
    * `:read_at` - when the read behind `events_attrs` began. A row written
      since is not deleted: the read may have been too early to hold it.
    * `:unlisted` - stretches of a calendar the read could not answer for in
      full, as `{provider_calendar_id, from, to}`. The calendar's rows
      overlapping one are not deleted.
    * `:unread` - the `provider_event_id`s of events the read could not make
      anything of, or for events of a feed that share a UID, that UID
      (`Ics.Feed.parse/2`). Their rows, every occurrence's included, are not
      deleted.
  """
  @spec replace_cached_rows(pos_integer(), scope(), [map()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def replace_cached_rows(calendar_integration_id, scope, events_attrs, opts \\ [])
      when is_list(events_attrs) do
    keep = Keyword.get(opts, :keep, [])
    local_fields = @local_fields ++ keep

    under_lock(calendar_integration_id, fn ->
      {_deleted, rows} =
        ProviderCalendarEventSchema
        |> where([e], e.calendar_integration_id == ^calendar_integration_id)
        |> where_scope(scope)
        |> where_written_before(opts[:read_at])
        |> where_listed(calendar_integration_id, Keyword.get(opts, :unlisted, []))
        |> where_read(Keyword.get(opts, :unread, []))
        |> select([e], {e.uid, map(e, ^[:created_by_tymeslot | local_fields])})
        |> Repo.delete_all()

      replaced = Map.new(rows)

      count =
        events_attrs
        |> Enum.map(&keep_local_fields(&1, replaced[&1.uid], local_fields))
        |> RowBatches.split()
        |> Enum.sum_by(fn batch ->
          {:ok, count} = ProviderCalendarEventQueries.upsert_batch(batch, keep)
          count
        end)

      ListedDateChoiceQueries.hand_on(calendar_integration_id, events_attrs)
      drop_orphaned_overrides(calendar_integration_id, scope, Map.keys(replaced))
      count
    end)
  end

  defp where_written_before(query, nil), do: query
  defp where_written_before(query, read_at), do: where(query, [e], e.updated_at < ^read_at)

  defp where_listed(query, calendar_integration_id, unlisted) do
    Enum.reduce(unlisted, query, fn {provider_calendar_id, from, to}, query ->
      kept =
        ProviderCalendarEventSchema
        |> where([e], e.calendar_integration_id == ^calendar_integration_id)
        |> where([e], e.provider_calendar_id == ^provider_calendar_id)
        |> ProviderCalendarEventQueries.where_overlapping_range(from, to)
        |> select([e], e.id)

      where(query, [e], e.id not in subquery(kept))
    end)
  end

  defp where_read(query, []), do: query

  defp where_read(query, unread) do
    query
    |> where([e], is_nil(e.provider_event_id) or e.provider_event_id not in ^unread)
    |> where(
      [e],
      is_nil(fragment("?->>'published_uid'", e.provider_metadata)) or
        fragment("?->>'published_uid'", e.provider_metadata) not in ^unread
    )
  end

  defp keep_local_fields(attrs, nil, _local_fields), do: attrs

  defp keep_local_fields(attrs, replaced, local_fields) do
    attrs
    |> Map.merge(Map.take(replaced, local_fields))
    |> Map.update(
      :created_by_tymeslot,
      replaced.created_by_tymeslot,
      &(&1 || replaced.created_by_tymeslot)
    )
  end

  # Only an unscoped refresh is a complete read of the integration (a feed,
  # fetched whole or not at all), so only there is a row it did not put back
  # an event that is gone. A scoped one can leave rows out because the read
  # narrowed (a deselected calendar, a calendar no longer read), so the
  # organiser's choices on them stay.
  defp drop_orphaned_overrides(calendar_integration_id, :all, uids),
    do: BookabilityOverrideQueries.delete_orphaned(calendar_integration_id, uids)

  defp drop_orphaned_overrides(_calendar_integration_id, _scope, _uids), do: 0

  defp where_scope(query, :all), do: query

  defp where_scope(query, {:role, role}) when role in @roles,
    do: where(query, [e], e.role == ^role)

  defp where_scope(query, {:calendar, provider_calendar_id, role}) when role in @roles,
    do: where(query, [e], e.provider_calendar_id == ^provider_calendar_id and e.role == ^role)

  defp where_scope(query, {:role_except_calendars, role, provider_calendar_ids})
       when role in @roles and is_list(provider_calendar_ids),
       do:
         where(
           query,
           [e],
           e.role == ^role and e.provider_calendar_id not in ^provider_calendar_ids
         )

  defp where_scope(query, {:calendars, provider_calendar_ids})
       when is_list(provider_calendar_ids),
       do: where(query, [e], e.provider_calendar_id in ^provider_calendar_ids)

  @doc """
  Deletes cached events that ended before `cutoff`, timed events by `end_at`
  and all-day events by `end_date`, one integration at a time under its cache
  lock. Returns how many rows each integration that lost any lost, by id.
  """
  @spec prune_ended_before(DateTime.t()) :: %{pos_integer() => pos_integer()}
  def prune_ended_before(cutoff) do
    cutoff_date = DateTime.to_date(cutoff)

    ended =
      from(e in ProviderCalendarEventSchema,
        where:
          (e.all_day == false and e.end_at < ^cutoff) or
            (e.all_day == true and e.end_date < ^cutoff_date)
      )

    prune_per_integration(ended)
  end

  @doc """
  Deletes all cached events belonging to inactive integrations, one
  integration at a time under its cache lock. Returns how many rows each
  integration that lost any lost, by id.

  One whose availability is read from the cache
  (`ProviderConfig.cached_availability?/1`) keeps its events: they are all it
  has to block with from the moment it is switched on again until a sync has
  got through.
  """
  @spec prune_inactive_integrations() :: %{pos_integer() => pos_integer()}
  def prune_inactive_integrations do
    prune_per_integration(
      from(e in ProviderCalendarEventSchema,
        join: i in assoc(e, :calendar_integration),
        where: i.is_active == false,
        where: i.provider not in ^ProviderConfig.cached_availability_provider_strings()
      )
    )
  end

  defp prune_per_integration(rows) do
    rows
    |> distinct(true)
    |> select([e], e.calendar_integration_id)
    |> Repo.all()
    |> Enum.reduce(%{}, fn integration_id, pruned ->
      case under_lock(integration_id, fn ->
             {count, _rows} =
               rows
               |> where([e], e.calendar_integration_id == ^integration_id)
               |> Repo.delete_all()

             count
           end) do
        {:ok, 0} -> pruned
        {:ok, count} -> Map.put(pruned, integration_id, count)
        {:error, :integration_gone} -> pruned
      end
    end)
  end
end
