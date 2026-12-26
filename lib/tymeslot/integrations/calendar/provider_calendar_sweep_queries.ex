defmodule Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries do
  @moduledoc """
  Database queries for sweeping the cached rows of one calendar that a
  complete listing of it no longer returned
  (`Tymeslot.Integrations.Calendar.Google.CacheSweep`,
  `Tymeslot.Integrations.Calendar.Outlook.FeedSweep`).

  A row is a candidate only while nothing has written it since the listing
  began, and while it holds no local change still waiting for the server.
  "Written" is read from `updated_at`, which every write of an event stamps, but
  not a change of the calendar's label alone
  (`ProviderCalendarLabelQueries.relabel/4`): the sync's upsert
  (`upsert_batch/1` sets it along with `synced_at`), and the calendar grid's
  creates and edits, which leave `synced_at` as the last sync set it.
  `delete_candidates/4` checks both again, so a row written between reading the
  candidates and deleting them is kept. `Outlook.FeedSweep` deletes through
  `Outlook.FeedHoldings` instead, which checks only that the row is still filed
  as it was.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.BookabilityOverrideQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  @synced "synced"

  @typedoc "What a sweep needs to know about a candidate row."
  @type candidate :: %{id: integer(), uid: String.t(), provider_event_id: String.t() | nil}

  @doc """
  The rows of the integration `calendar_integration_id` filed under
  `provider_calendar_id` that overlap `range_start`..`range_end` (with the
  overlap `ProviderCalendarEventQueries.where_overlapping_range/3` applies)
  and have not been written since `unwritten_since`: all of them, or with
  `series` a master's id, only the rows of that recurring event's instances.
  """
  @spec list_candidates(
          integer(),
          String.t(),
          DateTime.t(),
          DateTime.t(),
          DateTime.t(),
          String.t() | nil
        ) :: [candidate()]
  def list_candidates(
        calendar_integration_id,
        provider_calendar_id,
        range_start,
        range_end,
        unwritten_since,
        series \\ nil
      ) do
    ProviderCalendarEventSchema
    |> where_sweepable(calendar_integration_id, provider_calendar_id, unwritten_since)
    |> ProviderCalendarEventQueries.where_overlapping_range(range_start, range_end)
    |> where_in_series(series)
    |> select([e], %{id: e.id, uid: e.uid, provider_event_id: e.provider_event_id})
    |> Repo.all()
  end

  @doc """
  Counts the rows of the integration written from the provider events
  `event_ids` as written now, for events a listing returned but whose content
  could not be cached: their rows stand as they are.
  """
  @spec keep(integer(), [String.t()]) :: :ok
  def keep(_calendar_integration_id, []), do: :ok

  def keep(calendar_integration_id, event_ids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], e.provider_event_id in ^event_ids)
    |> Repo.update_all(set: [updated_at: DateTime.utc_now(:microsecond)])

    :ok
  end

  @doc """
  Deletes the rows `ids` of the integration filed under
  `provider_calendar_id` that are still unwritten since `unwritten_since`.
  Returns the uids of the rows deleted. The listing showed their events
  gone, so the bookability choices no remaining row carries go with them
  (`BookabilityOverrideQueries.delete_orphaned/2`).
  """
  @spec delete_candidates(integer(), String.t(), [integer()], DateTime.t()) :: [String.t()]
  def delete_candidates(_calendar_integration_id, _provider_calendar_id, [], _unwritten_since),
    do: []

  def delete_candidates(calendar_integration_id, provider_calendar_id, ids, unwritten_since) do
    ids
    |> Enum.chunk_every(1000)
    |> Enum.flat_map(fn chunk ->
      ProviderCalendarEventSchema
      |> where_sweepable(calendar_integration_id, provider_calendar_id, unwritten_since)
      |> where([e], e.id in ^chunk)
      |> delete_rows(calendar_integration_id)
    end)
  end

  @doc """
  Deletes the rows of the integration with a uid in `uids`, under whichever
  calendar they are filed, that are still unwritten since `unwritten_since`,
  for events a calendar reports cancelled. Otherwise as `delete_candidates/4`.
  """
  @spec delete_unwritten(integer(), [String.t()], DateTime.t()) :: [String.t()]
  def delete_unwritten(calendar_integration_id, uids, unwritten_since) do
    uids
    |> Enum.chunk_every(1000)
    |> Enum.flat_map(fn chunk ->
      ProviderCalendarEventSchema
      |> where_unwritten(calendar_integration_id, unwritten_since)
      |> where([e], e.uid in ^chunk)
      |> delete_rows(calendar_integration_id)
    end)
  end

  defp delete_rows(query, calendar_integration_id) do
    {_count, uids} = query |> select([e], e.uid) |> Repo.delete_all()

    BookabilityOverrideQueries.delete_orphaned(calendar_integration_id, uids)
    uids
  end

  defp where_in_series(query, nil), do: query

  defp where_in_series(query, master_id),
    do: where(query, [e], e.recurring_event_id == ^master_id)

  defp where_sweepable(query, calendar_integration_id, provider_calendar_id, unwritten_since) do
    query
    |> where_unwritten(calendar_integration_id, unwritten_since)
    |> where([e], e.provider_calendar_id == ^provider_calendar_id)
  end

  defp where_unwritten(query, calendar_integration_id, unwritten_since) do
    where(
      query,
      [e],
      e.calendar_integration_id == ^calendar_integration_id and
        e.updated_at < ^unwritten_since and
        e.sync_state == ^@synced
    )
  end
end
