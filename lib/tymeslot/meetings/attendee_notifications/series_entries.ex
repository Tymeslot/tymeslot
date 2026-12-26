defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesEntries do
  @moduledoc """
  The entries attendee emails put in guests' calendars, and the SEQUENCE
  each was last sent at, recorded apart from the events' cached rows.

  The cached rows' notified state and revision
  (`Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity`) cannot say alone
  which occurrences a guest was emailed about on their own: a write to a
  whole series drops those rows and a sync brings them back blank
  (`Tymeslot.CalendarGrid.SeriesEdit`), so an email about every occurrence
  sent after it would neither move those entries nor, on a later
  cancellation, remove them. Each entry an email sends is recorded here
  instead, against the series as its provider addresses it as a whole
  (`Tymeslot.Integrations.Calendar.Recurrence.Occurrence.series_address/1`), which the write
  leaves as it was.

  The record keeps the UID the guest holds, never one looked up again: an
  edit of every occurrence that moves them gives each a new original start,
  and so a new uid, once synced, and an edit of one occurrence and every
  following one makes those a series of their own. Either files the entries
  under the UIDs their occurrences will have (`refile/2`,
  `Tymeslot.CalendarGrid.SeriesCarry`).

  An event moved to another calendar gets a new uid there, while its guests
  keep the entry they have. Its record moves with it (`move/3`) and says
  which uid the event is filed under now, so that emails sent after the move
  still name the entry the guests hold (`held_uid/2`).

  An email can go to one guest alone, for one date: an invitation, or a
  removal. So the record also says which guests hold each entry (`:held_by`),
  and an email about every occurrence changes only the entries its recipient
  holds: a guest removed from one date does not get it back, and nobody gets a
  date only another guest was invited to. The SEQUENCE of an entry nobody holds
  any more is kept, as an invitation sent later has to go out above it.

  A single event is recorded on its own, under the address its provider would
  give it as a series: its id, or its CalDAV resource. So the record stays its
  own when the event is given a repeat rule, or a series loses the one it has.
  An Exchange event is addressed by its item id, which it keeps when a sync
  gives it its iCalendar UID
  (`Tymeslot.Integrations.Calendar.Exchange.StandInQueries`), and an event
  whose id is not known by its uid. The record of a single event carries the
  SEQUENCE of an email to one guest alone, an invitation or a removal, which
  the cached row's revision does not count.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntryQueries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Meetings.AttendeeNotifications.UnfiledEntries

  @typedoc "Who an email went to, by address trimmed and lower-cased (see `record/3`)."
  @type told :: {:sent, [String.t()]} | {:cancelled, [String.t()]} | :holders

  @typedoc """
  Where the entry of an event is once a write to its series refiled it: the
  `:address` it is recorded at (`address_key/1`), the `:uid` its guests hold it
  under and the `:filed_uid` of the event there, with the addresses of the
  guests who hold entries of the series but are not on the event
  (`:other_guests`, `SeriesGuests`). An event carries it as `:guest_entry` from
  the write until a sync caches the event anew.
  """
  @type guest_entry :: %{
          required(:address) => String.t(),
          required(:uid) => String.t(),
          required(:filed_uid) => String.t(),
          optional(:other_guests) => [String.t()]
        }

  @doc """
  Records `entries`, each sent at its `:sequence`, as entries of the series
  `event` (a cached row, or the map of one) belongs to, or of `event` itself
  outside one.

  `told` says who the email that sent them went to, in `event`'s name:
  `{:sent, addresses}` now hold the entries, `{:cancelled, addresses}` no
  longer do, and `:holders` (the default), for the entries an email about another
  occurrence changed too, are the guests who hold each already.
  """
  @spec record(map(), [SeriesIdentity.entry()], told()) :: :ok
  def record(event, entries, told \\ :holders) do
    with {:ok, integration_id, address} <- address(event),
         do: put(integration_id, address, event, entries, told)

    :ok
  end

  defp put(integration_id, address, event, entries, told) do
    SeriesEntryQueries.put_all(integration_id, address, fn rows ->
      recorded = Map.new(rows, &{&1.entry_uid, &1})

      entries
      |> Enum.map(&Map.put(&1, :held_by, held_by(told, Map.get(recorded, &1[:uid]), event)))
      |> Enum.flat_map(&attrs/1)
    end)
  end

  defp held_by(:holders, recorded, _event), do: recorded && recorded.held_by

  defp held_by({:sent, addresses}, recorded, event),
    do: Enum.uniq(holders(recorded, event) ++ addresses)

  defp held_by({:cancelled, addresses}, recorded, event),
    do: holders(recorded, event) -- addresses

  # Who holds `event`'s entry before the email: whoever the record says. Where
  # it does not say, every guest, unless nothing was ever sent to them all.
  defp holders(%{held_by: holders}, _event) when is_list(holders), do: holders

  defp holders(recorded, event) do
    if recorded || SeriesIdentity.sent_to_all?(event), do: guests(event), else: []
  end

  defp guests(event) do
    event
    |> Map.get(:attendees)
    |> List.wrap()
    |> Enum.map(&Recipients.email/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  The entries recorded for the series `event` belongs to, or for `event`
  itself outside one, each with the SEQUENCE it was last sent at as
  `:sent_sequence`. One recorded without the uid it is filed under is filed
  first, where the cache tells it (`UnfiledEntries.file/2`).
  """
  @spec recorded(map()) :: [SeriesIdentity.entry()]
  def recorded(event) do
    case address(event) do
      {:ok, integration_id, address} ->
        integration_id
        |> SeriesEntryQueries.list(address)
        |> UnfiledEntries.file(event)
        |> Enum.map(&to_entry/1)

      :none ->
        []
    end
  end

  @doc """
  The SEQUENCE the entry `uid` was last sent at for an event in `event`'s
  integration, nil when none is recorded. The guests' UID names one entry
  wherever in the integration it is recorded, as an event emailed about before
  its id was known is not where it is addressed now.
  """
  @spec sent_sequence(map(), String.t() | nil) :: non_neg_integer() | nil
  def sent_sequence(%{calendar_integration_id: integration_id}, uid)
      when is_integer(integration_id) and is_binary(uid),
      do: SeriesEntryQueries.highest_sequence(integration_id, uid)

  def sent_sequence(_event, _uid), do: nil

  @doc """
  The UID the guests hold the entry by that is filed under `filed_uid`, among
  the entries `recorded`, nil when none of them is: another UID than the
  event's own after a move to another calendar.
  """
  @spec held_uid([SeriesIdentity.entry()], String.t() | nil) :: String.t() | nil
  def held_uid(recorded, filed_uid) do
    Enum.find_value(recorded, fn entry ->
      if entry.filed_uid == filed_uid, do: entry.uid
    end)
  end

  @doc """
  `uid` for a new entry of the event filed under `filed_uid` in the
  integration, or a variant of it when the guests already hold `uid` as the
  entry of another event: a series moved by a day gives each occurrence the uid
  its neighbour's entry was sent under.
  """
  @spec free_uid(map(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def free_uid(%{calendar_integration_id: integration_id}, uid, filed_uid)
      when is_integer(integration_id) and is_binary(uid) do
    [uid]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{uid}-#{&1}"))
    |> Enum.find(&(not SeriesEntryQueries.held_elsewhere?(integration_id, &1, filed_uid)))
  end

  def free_uid(_event, uid, _filed_uid), do: uid

  @doc """
  Moves the record of the series `event` belongs to, or of `event` itself
  outside one, to where a move to another calendar put it: `entries`, each
  under the `:filed_uid` it has there, are recorded at `to` and what was
  recorded for `event` is forgotten. `to` is the moved event as the
  destination keeps it, or for a whole series its integration's id and its
  address there.
  """
  @spec move(map(), map() | {pos_integer(), Occurrence.series_address()}, [
          SeriesIdentity.entry()
        ]) :: :ok
  def move(event, to, entries) do
    with {:ok, from_id, from_address} <- address(event),
         {:ok, to_id, to_address} <- destination(to) do
      SeriesEntryQueries.move_all(
        {from_id, from_address},
        {to_id, to_address},
        Enum.flat_map(entries, &attrs/1)
      )
    end

    :ok
  end

  @doc """
  Files entries of the series `event` belongs to where a write to it left them
  in its integration, each given with the address of the series it belongs to
  now, the `:filed_uid` it has there and its timing. One that is not recorded
  yet is recorded.
  """
  @spec refile(map(), [{Occurrence.series_address(), SeriesIdentity.entry()}]) :: :ok
  def refile(event, moves) do
    with {:ok, integration_id, from} <- address(event) do
      moves = for {to, entry} <- moves, attrs <- attrs(entry), do: {address_key(to), attrs}
      SeriesEntryQueries.refile_all(integration_id, from, moves)
    end

    :ok
  end

  defp destination({integration_id, address}), do: {:ok, integration_id, address_key(address)}
  defp destination(event), do: address(event)

  @doc "Forgets the entry `uid` of the series `event` belongs to, once cancelled."
  @spec forget(map(), String.t() | nil) :: :ok
  def forget(_event, nil), do: :ok

  def forget(event, uid) do
    with {:ok, integration_id, address} <- address(event),
         do: SeriesEntryQueries.delete(integration_id, address, uid)

    :ok
  end

  @doc """
  Forgets the series and single events the cache no longer holds, whose
  entries all ended, and were last written or held (`hold/2`), before
  `cutoff`, the oldest date any sync still reaches
  (`Tymeslot.Workers.CalendarCachePruneWorker`). Nothing moves or cancels
  their entries again. Answers how many entries went.
  """
  @spec forget_stale(DateTime.t()) :: non_neg_integer()
  def forget_stale(cutoff) do
    {resources, others} =
      cutoff
      |> SeriesEntryQueries.stale_addresses()
      |> Enum.split_with(fn {_integration_id, address} ->
        String.starts_with?(address, "resource:")
      end)

    gone = others ++ Enum.reject(resources, cached_resources?(resources))
    SeriesEntryQueries.delete_stale(gone, cutoff)
  end

  # Whether the cache holds a resource, whose href only the application knows
  # how to compare (`address_key/1`).
  defp cached_resources?(resources) do
    cached =
      resources
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> ProviderCalendarResourceQueries.list_hrefs()
      |> MapSet.new(fn {integration_id, href} ->
        {integration_id, address_key({:resource, href})}
      end)

    &MapSet.member?(cached, &1)
  end

  @doc """
  Keeps the entries of the series at `address` in the integration
  `integration_id` from `forget_stale/1` while a write to the whole series
  has left its cache empty until the next sync, however long ago they were
  sent.
  """
  @spec hold(pos_integer(), Occurrence.series_address()) :: :ok
  def hold(integration_id, address),
    do: SeriesEntryQueries.touch_all(integration_id, address_key(address))

  @doc "Forgets every entry of the series `event` belongs to, once it is cancelled."
  @spec forget_series(map()) :: :ok
  def forget_series(event) do
    with {:ok, integration_id, address} <- address(event),
         do: SeriesEntryQueries.delete_all(integration_id, address)

    :ok
  end

  defp address(%{calendar_integration_id: integration_id, guest_entry: %{address: address}})
       when is_integer(integration_id),
       do: {:ok, integration_id, address}

  defp address(%{calendar_integration_id: integration_id} = event)
       when is_integer(integration_id) do
    case Occurrence.series_address(event) do
      {:ok, address} -> {:ok, integration_id, address_key(address)}
      {:error, _not_a_series} -> own_address(integration_id, event)
    end
  end

  defp address(_event), do: :none

  defp own_address(integration_id, event) do
    case {Map.get(event, :provider_event_id), Map.get(event, :uid)} do
      {id, _uid} when is_binary(id) and id != "" ->
        {:ok, integration_id, address_key({id_kind(event), id})}

      {_no_id, uid} when is_binary(uid) and uid != "" ->
        {:ok, integration_id, address_key({:event, uid})}

      _unidentified ->
        :none
    end
  end

  defp id_kind(event) do
    provider = Map.get(event, :provider)

    cond do
      ProviderConfig.oauth_provider?(provider) -> :master
      ProviderConfig.resource_series?(provider) -> :resource
      true -> :event
    end
  end

  @doc """
  How a record names the series, or the single event, at an address. A CalDAV
  resource goes by its decoded path (`UrlBuilder.comparable_href/1`): the href
  it was written to is not always the one the server lists it under.
  """
  @spec address_key({atom(), String.t()}) :: String.t()
  def address_key({:resource, href}), do: "resource:#{resource_path(href)}"
  def address_key({kind, id}), do: "#{kind}:#{id}"

  # The decoded path, unless it is no text PostgreSQL stores.
  defp resource_path(href) do
    path = UrlBuilder.comparable_href(href)

    if String.valid?(path) and not String.contains?(path, <<0>>),
      do: path,
      else: UrlBuilder.href_path(href)
  end

  defp attrs(%{uid: uid, start: from, end: to} = entry) do
    [
      from
      |> timing_attrs(to)
      |> Map.merge(%{
        entry_uid: uid,
        filed_uid: filed_uid(entry),
        held_by: Map.get(entry, :held_by),
        sent_sequence: sequence(entry)
      })
    ]
  end

  defp attrs(_untimed), do: []

  defp timing_attrs(%Date{} = from, %Date{} = to), do: %{start_date: from, end_date: to}
  defp timing_attrs(%DateTime{} = from, %DateTime{} = to), do: %{start_at: from, end_at: to}

  # Kept only where it says something the entry's own UID does not.
  defp filed_uid(%{filed_uid: filed, uid: uid}) when filed != uid, do: filed
  defp filed_uid(_filed_as_held), do: nil

  defp sequence(entry), do: Map.get(entry, :sequence) || 0

  defp to_entry(%SeriesEntrySchema{} = row) do
    %{
      uid: row.entry_uid,
      filed_uid: row.filed_uid || row.entry_uid,
      held_by: row.held_by,
      start: row.start_date || row.start_at,
      end: row.end_date || row.end_at,
      sent_sequence: row.sent_sequence
    }
  end
end
