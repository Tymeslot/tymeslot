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

  The record keeps the UID the guest holds, never one looked up again: a
  Google edit of every occurrence that moves them gives each a new original
  start, and so a new uid, once synced.

  An event moved to another calendar gets a new uid there, while its guests
  keep the entry they have. Its record moves with it (`move/3`) and says
  which uid the event is filed under now, so that emails sent after the move
  still name the entry the guests hold (`held_uid/2`).

  A single event is recorded on its own, addressed by its uid, or on
  Exchange by its item id, which it keeps when a sync gives it its iCalendar
  UID (`Tymeslot.Integrations.Calendar.Exchange.StandInQueries`). Its record
  carries the SEQUENCE of an email to one guest alone, an invitation or a
  removal, which the cached row's revision does not count. An event whose
  series cannot be addressed is recorded the same way.
  """

  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntryQueries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  @doc """
  Records `entries`, each sent at its `:sequence`, as entries of the series
  `event` (a cached row, or the map of one) belongs to, or of `event` itself
  outside one.
  """
  @spec record(map(), [SeriesIdentity.entry()]) :: :ok
  def record(event, entries) do
    with {:ok, integration_id, address} <- address(event) do
      SeriesEntryQueries.put_all(integration_id, address, Enum.flat_map(entries, &attrs/1))
    end

    :ok
  end

  @doc """
  The entries recorded for the series `event` belongs to, or for `event`
  itself outside one, each with the SEQUENCE it was last sent at as
  `:sent_sequence`.
  """
  @spec recorded(map()) :: [SeriesIdentity.entry()]
  def recorded(event) do
    case address(event) do
      {:ok, integration_id, address} ->
        integration_id |> SeriesEntryQueries.list(address) |> Enum.map(&to_entry/1)

      :none ->
        []
    end
  end

  @doc """
  The SEQUENCE the entry `uid` of the series `event` belongs to was last
  sent at, nil when none is recorded.
  """
  @spec sent_sequence(map(), String.t() | nil) :: non_neg_integer() | nil
  def sent_sequence(_event, nil), do: nil

  def sent_sequence(event, uid) do
    Enum.find_value(recorded(event), fn
      %{uid: ^uid, sent_sequence: sequence} -> sequence
      _other -> nil
    end)
  end

  @doc """
  The UID the guests hold the entry by that is filed under `filed_uid`, among
  the entries `recorded`: another one after a move to another calendar, and
  `filed_uid` itself otherwise.
  """
  @spec held_uid([SeriesIdentity.entry()], String.t() | nil) :: String.t() | nil
  def held_uid(recorded, filed_uid) do
    Enum.find_value(recorded, filed_uid, fn entry ->
      if entry.filed_uid == filed_uid, do: entry.uid
    end)
  end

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
  def forget_stale(cutoff), do: SeriesEntryQueries.delete_stale(cutoff)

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

  defp address(%{calendar_integration_id: integration_id} = event)
       when is_integer(integration_id) do
    case Occurrence.series_address(event) do
      {:ok, address} -> {:ok, integration_id, address_key(address)}
      {:error, _not_a_series} -> own_address(integration_id, event)
    end
  end

  defp address(_event), do: :none

  defp own_address(integration_id, event) do
    item_id =
      if ProviderConfig.ews?(Map.get(event, :provider)), do: Map.get(event, :provider_event_id)

    case item_id || Map.get(event, :uid) do
      id when is_binary(id) and id != "" -> {:ok, integration_id, address_key({:event, id})}
      _unidentified -> :none
    end
  end

  defp address_key({kind, id}), do: "#{kind}:#{id}"

  defp attrs(%{uid: uid, start: from, end: to} = entry) do
    [
      from
      |> timing_attrs(to)
      |> Map.merge(%{entry_uid: uid, filed_uid: filed_uid(entry), sent_sequence: sequence(entry)})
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
      start: row.start_date || row.start_at,
      end: row.end_date || row.end_at,
      sent_sequence: row.sent_sequence
    }
  end
end
