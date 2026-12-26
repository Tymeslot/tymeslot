defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesEntryQueries do
  @moduledoc """
  Data access for `attendee_series_entries`: the entries attendee emails put
  in guests' calendars for each recurring series, and for each single event,
  which is a "series" of its own here.
  """
  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Repo

  @doc "Every entry recorded for the series `address` of the integration."
  @spec list(integer(), String.t()) :: [SeriesEntrySchema.t()]
  def list(integration_id, address) do
    integration_id
    |> series(address)
    |> order_by([e], asc: e.id)
    |> Repo.all()
  end

  @doc "The highest SEQUENCE the integration's entry `uid` was sent at, nil when none is recorded."
  @spec highest_sequence(integer(), String.t()) :: non_neg_integer() | nil
  def highest_sequence(integration_id, uid) do
    Repo.one(
      from(e in SeriesEntrySchema,
        where: e.calendar_integration_id == ^integration_id and e.entry_uid == ^uid,
        select: max(e.sent_sequence)
      )
    )
  end

  @doc """
  Records the entries `attrs` answers for the series `address` of the
  integration, given the entries recorded for it so far, each replacing the
  timing and the guests recorded for its UID. The SEQUENCE recorded only ever
  rises: the guests who already hold the entry keep the highest revision they
  were sent, whatever a later email to a newcomer went out at.

  The series' entries are locked while `attrs` runs, so that two emails to
  different guests cannot lose each other's. They are locked and written in UID
  order, so that two writes to one series cannot deadlock each other.
  """
  @spec put_all(integer(), String.t(), ([SeriesEntrySchema.t()] -> [map()])) :: :ok
  def put_all(integration_id, address, attrs) when is_function(attrs, 1) do
    Repo.transaction(fn ->
      integration_id
      |> series(address)
      |> order_by([e], asc: e.entry_uid)
      |> lock("FOR UPDATE")
      |> Repo.all()
      |> attrs.()
      |> Enum.sort_by(& &1.entry_uid)
      |> Enum.each(fn entry ->
        %SeriesEntrySchema{}
        |> SeriesEntrySchema.changeset(
          Map.merge(entry, %{calendar_integration_id: integration_id, series_address: address})
        )
        |> Repo.insert!(
          on_conflict: keep_highest_sequence(),
          conflict_target: [:calendar_integration_id, :series_address, :entry_uid]
        )
      end)
    end)

    :ok
  end

  @doc """
  Records `attrs` for the series `to` as `put_all/3` does, and forgets the
  series `from`, each an integration's id and an address in it. Nothing moves
  where they are the same.
  """
  @spec move_all({integer(), String.t()}, {integer(), String.t()}, [map()]) :: :ok
  def move_all(from, from, _attrs), do: :ok

  def move_all({from_id, from_address}, {to_id, to_address}, attrs) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        :ok = put_all(to_id, to_address, fn _recorded -> attrs end)
        delete_all(from_id, from_address)
      end)

    :ok
  end

  @doc """
  Files entries of the series `from` under other addresses and UIDs, with the
  timing they have there, each given as its new address and its attrs. An entry
  not recorded under `from` is recorded at its new address.
  """
  @spec refile_all(integer(), String.t(), [{String.t(), map()}]) :: :ok
  def refile_all(integration_id, from, moves) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        moves
        |> Enum.sort_by(fn {_to, attrs} -> attrs.entry_uid end)
        |> Enum.each(fn {to, attrs} ->
          {count, _rows} =
            integration_id
            |> series(from)
            |> where([e], e.entry_uid == ^attrs.entry_uid)
            |> Repo.update_all(set: [series_address: to] ++ SeriesEntrySchema.filing(attrs))

          if count == 0, do: put_all(integration_id, to, fn _recorded -> [attrs] end)
        end)
      end)

    :ok
  end

  @doc "The uids the integration's entries are filed under, for `refile/3`."
  @spec event_uids(integer()) :: [String.t()]
  def event_uids(integration_id) do
    Repo.all(
      from(e in SeriesEntrySchema,
        where: e.calendar_integration_id == ^integration_id,
        distinct: true,
        select: coalesce(e.filed_uid, e.entry_uid)
      )
    )
  end

  @doc """
  Files the entries of the event cached under `from_uid` under `to_uid`, the uid
  its row has been given. The guests keep the entry they have.
  """
  @spec refile(integer(), String.t(), String.t()) :: :ok
  def refile(integration_id, from_uid, to_uid) do
    Repo.update_all(
      from(e in SeriesEntrySchema,
        where: e.calendar_integration_id == ^integration_id,
        where: e.filed_uid == ^from_uid or (is_nil(e.filed_uid) and e.entry_uid == ^from_uid)
      ),
      set: [filed_uid: to_uid]
    )

    :ok
  end

  @doc "Files the entry `id` under `filed_uid`, unless it was filed since it was read."
  @spec file(integer(), String.t()) :: :ok
  def file(id, filed_uid) do
    Repo.update_all(
      from(e in SeriesEntrySchema, where: e.id == ^id and is_nil(e.filed_uid)),
      set: [filed_uid: filed_uid]
    )

    :ok
  end

  @doc """
  Whether the integration's entry `uid` is recorded for an event filed under
  another UID than both `uid` and `filed_uid`.
  """
  @spec held_elsewhere?(integer(), String.t(), String.t() | nil) :: boolean()
  def held_elsewhere?(integration_id, uid, filed_uid) do
    Repo.exists?(
      from(e in SeriesEntrySchema,
        where: e.calendar_integration_id == ^integration_id and e.entry_uid == ^uid,
        where: not is_nil(e.filed_uid) and e.filed_uid != ^(filed_uid || uid)
      )
    )
  end

  @doc "Forgets the entry `uid` of the series `address`."
  @spec delete(integer(), String.t(), String.t()) :: :ok
  def delete(integration_id, address, uid) do
    integration_id
    |> series(address)
    |> where([e], e.entry_uid == ^uid)
    |> Repo.delete_all()

    :ok
  end

  @doc "Forgets every entry of the series `address`."
  @spec delete_all(integer(), String.t()) :: :ok
  def delete_all(integration_id, address) do
    integration_id
    |> series(address)
    |> Repo.delete_all()

    :ok
  end

  defp series(integration_id, address) do
    from(e in SeriesEntrySchema,
      where: e.calendar_integration_id == ^integration_id and e.series_address == ^address
    )
  end

  @doc """
  Marks every entry of the series `address` as written now, which keeps
  the series from `delete_stale/2` for as long as a recent email would.
  """
  @spec touch_all(integer(), String.t()) :: :ok
  def touch_all(integration_id, address) do
    now = DateTime.utc_now(:second)

    integration_id
    |> series(address)
    |> Repo.update_all(set: [updated_at: now])

    :ok
  end

  @doc """
  Every series, as its integration's id and its address there, whose cache
  holds no occurrence any more and none of whose recorded entries ends, or was
  written, on or after `cutoff`: one deleted at its provider, or ended, long
  enough ago that no sync reaches it. Whether the cache still holds a CalDAV
  resource (`resource:<path>`) is left to the caller, as a cached row may spell
  its href another way.

  No condition alone will do. A write to a whole series drops its cached
  rows until the next sync, and a live series' invitation entry carries its
  first occurrence's timing, however long ago that was; that write marks
  the series' entries (`touch_all/2`) so that the gap cannot cost a long
  running series what its guests hold.
  """
  @spec stale_addresses(DateTime.t()) :: [{integer(), String.t()}]
  def stale_addresses(%DateTime{} = cutoff) do
    Repo.all(
      from(e in unreached(cutoff),
        where: not exists(cached_occurrences()),
        distinct: true,
        select: {e.calendar_integration_id, e.series_address}
      )
    )
  end

  @doc """
  Forgets the series `addresses` (`stale_addresses/1`), except one whose guests
  were emailed since. Answers how many entries went.
  """
  @spec delete_stale([{integer(), String.t()}], DateTime.t()) :: non_neg_integer()
  def delete_stale(addresses, %DateTime{} = cutoff) do
    Enum.reduce(addresses, 0, fn {integration_id, address}, total ->
      {count, _rows} =
        cutoff
        |> unreached()
        |> where([e], e.calendar_integration_id == ^integration_id)
        |> where([e], e.series_address == ^address)
        |> Repo.delete_all()

      total + count
    end)
  end

  defp unreached(cutoff) do
    cutoff = DateTime.truncate(cutoff, :second)

    from(e in SeriesEntrySchema,
      as: :entry,
      where: not exists(live_entries(cutoff, DateTime.to_date(cutoff)))
    )
  end

  # A cached row of the series the `:entry` row belongs to, as
  # `Tymeslot.Integrations.Calendar.Recurrence.Occurrence.series_address/1` addresses it: by its
  # master, which a master's own row carries as its provider id; or of a
  # single event recorded by its Exchange item id or its uid. Matching an
  # unrelated row only keeps a record longer.
  defp cached_occurrences do
    from(c in ProviderCalendarEventSchema,
      where:
        c.calendar_integration_id == parent_as(:entry).calendar_integration_id and
          (fragment("'master:' || ?", c.recurring_event_id) == parent_as(:entry).series_address or
             fragment("'master:' || ?", c.provider_event_id) == parent_as(:entry).series_address or
             fragment("'event:' || ?", c.uid) == parent_as(:entry).series_address or
             fragment("'event:' || ?", c.provider_event_id) == parent_as(:entry).series_address),
      select: 1
    )
  end

  defp live_entries(cutoff, cutoff_date) do
    from(o in SeriesEntrySchema,
      where:
        o.calendar_integration_id == parent_as(:entry).calendar_integration_id and
          o.series_address == parent_as(:entry).series_address and
          (o.end_at >= ^cutoff or o.end_date >= ^cutoff_date or o.updated_at >= ^cutoff),
      select: 1
    )
  end

  # Each later email replaces an entry's timing and guests; its SEQUENCE only
  # rises, and where a move filed it stays.
  # A function rather than a module attribute, which would make this
  # module a compile-time dependent of the schema.
  defp keep_highest_sequence do
    from(e in SeriesEntrySchema,
      update: [
        set: [
          start_at: fragment("EXCLUDED.start_at"),
          end_at: fragment("EXCLUDED.end_at"),
          start_date: fragment("EXCLUDED.start_date"),
          end_date: fragment("EXCLUDED.end_date"),
          filed_uid: fragment("COALESCE(?, EXCLUDED.filed_uid)", e.filed_uid),
          held_by: fragment("EXCLUDED.held_by"),
          sent_sequence: fragment("GREATEST(?, EXCLUDED.sent_sequence)", e.sent_sequence),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end
end
