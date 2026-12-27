defmodule Tymeslot.Meetings.AttendeeNotifications.UnfiledEntries do
  @moduledoc """
  Files the entries of a series that were recorded without saying which guests
  hold them or which occurrence they belong to: rows with neither `held_by` nor
  `filed_uid`, as releases up to v1.66.0 wrote them.

  Such an entry is taken to be filed under the UID the guests hold. That is
  wrong once an edit of the whole series moved it: Google and CalDAV put an
  occurrence's start in its uid, so a sync caches the occurrence under a new
  one, while the entry was recorded at its new start under the old. An email
  about the occurrence would miss it and give the guests a second entry.

  `file/2` finds the occurrence of such an entry in the cache: the one with the
  entry's uid, or, when no occurrence has that uid any more, the one the series
  puts at the entry's start. The answer is stored, since the next move of the
  series changes that start again. An entry whose occurrence is not cached, or
  has an entry already, is left as it is.
  """

  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Integrations.Calendar.Recurrence.SeriesStart
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntryQueries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntrySchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  @doc """
  `entries`, all that is recorded for the series `event` belongs to, with the
  unfiled ones among them filed where their occurrence is cached. Reads the
  cache only when there are any.
  """
  @spec file([SeriesEntrySchema.t()], map()) :: [SeriesEntrySchema.t()]
  def file(entries, event) do
    with true <- Enum.any?(entries, &unfiled?/1),
         {:ok, address} <- Occurrence.series_address(event) do
      occurrences = occurrences(event, address)
      taken = MapSet.new(entries, &(&1.filed_uid || &1.entry_uid))

      {entries, _taken} = Enum.map_reduce(entries, taken, &file_one(&1, &2, occurrences))
      entries
    else
      _nothing_to_file -> entries
    end
  end

  defp unfiled?(%{filed_uid: filed_uid, held_by: held_by}),
    do: is_nil(filed_uid) and is_nil(held_by)

  # The event itself may have left the cache already, when it was deleted.
  defp occurrences(%{calendar_integration_id: integration_id} = event, address) do
    integration_id
    |> ProviderCalendarSeriesQueries.list_rows(address)
    |> Enum.concat([event])
    |> Enum.filter(&is_binary(Map.get(&1, :uid)))
    |> Enum.uniq_by(& &1.uid)
  end

  defp file_one(entry, taken, occurrences) do
    with true <- unfiled?(entry),
         %{} = occurrence <- occurrence_of(entry, occurrences),
         filed_uid = SeriesIdentity.filed_uid(occurrence),
         false <- filed_uid == SeriesIdentity.series_uid(occurrence),
         false <- MapSet.member?(taken, filed_uid) do
      :ok = SeriesEntryQueries.file(entry.id, filed_uid)
      {%{entry | filed_uid: filed_uid}, MapSet.put(taken, filed_uid)}
    else
      _stays -> {entry, taken}
    end
  end

  defp occurrence_of(entry, occurrences) do
    start = entry.start_date || entry.start_at

    Enum.find(occurrences, &(&1.uid == entry.entry_uid)) ||
      Enum.find(occurrences, &(stamped_near?(&1.uid, start) and starts_at?(&1, start)))
  end

  # Reading an occurrence's slot parses its whole document on CalDAV, so only
  # those whose uid names the start's day, in whatever zone, are read.
  defp stamped_near?(uid, start) do
    day = if is_struct(start, DateTime), do: DateTime.to_date(start), else: start
    days = for offset <- -1..1, do: day |> Date.add(offset) |> Calendar.strftime("%Y%m%d")

    String.contains?(uid, days)
  end

  defp starts_at?(occurrence, start) do
    case {SeriesStart.slot_of_cached(occurrence), start} do
      {%DateTime{} = slot, %DateTime{}} -> DateTime.compare(slot, start) == :eq
      {%Date{} = slot, %Date{}} -> Date.compare(slot, start) == :eq
      _other -> false
    end
  end
end
