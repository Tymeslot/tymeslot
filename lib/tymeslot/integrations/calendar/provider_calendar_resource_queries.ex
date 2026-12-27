defmodule Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries do
  @moduledoc """
  Database queries over every cached row of one CalDAV resource.

  A CalDAV series is one resource on the server, and the sync caches one row
  per occurrence of it, all sharing the resource's href as their
  `provider_event_id` and its document as their `raw_ical`. A write to the
  resource therefore lands on every one of those rows at once. The per-row
  queries stay in `ProviderCalendarEventQueries`.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  @doc """
  Records `document` as the resource at `href` now reads, on every cached row
  of it, and forgets their ETag: the write that produced the document came
  back without one, and a `nil` ETag sends the next write to the resource
  down the path that re-reads it first. Returns the number of rows updated.
  """
  @spec replace_document(integer(), String.t(), String.t()) :: non_neg_integer()
  def replace_document(calendar_integration_id, href, document)
      when is_binary(href) and is_binary(document) do
    {count, _rows} =
      ProviderCalendarEventSchema
      |> where(
        [e],
        e.calendar_integration_id == ^calendar_integration_id and e.provider_event_id == ^href
      )
      |> Repo.update_all(set: [raw_ical: document, etag: nil, updated_at: DateTime.utc_now()])

    count
  end

  @doc """
  The `{uid, href}` of every cached event of the integration that overlaps
  `{range_start, range_end}` and has an href.
  """
  @spec list_refs_in_window(integer(), {DateTime.t(), DateTime.t()}) :: [{String.t(), String.t()}]
  def list_refs_in_window(calendar_integration_id, {range_start, range_end}) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], not is_nil(e.provider_event_id))
    |> ProviderCalendarEventQueries.where_overlapping_range(range_start, range_end)
    |> select([e], {e.uid, e.provider_event_id})
    |> Repo.all()
  end

  @doc """
  The UID of its series for each of the cached events `uids` that is an
  occurrence of one, by the event's uid. An occurrence is cached as
  `<UID>_<suffix>`, with the series' own UID in its metadata.
  """
  @spec series_uids(integer(), [String.t()]) :: %{String.t() => String.t()}
  def series_uids(calendar_integration_id, uids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id and e.uid in ^uids)
    |> where([e], fragment("starts_with(?, (? ->> 'uid') || '_')", e.uid, e.provider_metadata))
    |> select([e], {e.uid, fragment("? ->> 'uid'", e.provider_metadata)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Those of `series_uids` of which another event than `uids` is cached: an
  occurrence, or the row standing in for the series under its own UID.
  """
  @spec series_cached_beside(integer(), [String.t()], [String.t()]) :: MapSet.t(String.t())
  def series_cached_beside(calendar_integration_id, series_uids, uids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id and e.uid not in ^uids)
    |> where(
      [e],
      e.uid in ^series_uids or fragment("? ->> 'uid'", e.provider_metadata) in ^series_uids
    )
    |> select([e], [e.uid, fragment("? ->> 'uid'", e.provider_metadata)])
    |> Repo.all()
    |> List.flatten()
    |> MapSet.new()
    |> MapSet.intersection(MapSet.new(series_uids))
  end

  @typedoc "A cached row of a document: where it is filed, and whether it holds no queued change."
  @type document_row :: %{
          uid: String.t(),
          document_uid: String.t(),
          provider_calendar_id: String.t() | nil,
          provider_event_id: String.t() | nil,
          synced?: boolean()
        }

  @doc """
  The cached rows of the events with the iCalendar UIDs `document_uids`: the
  row of a one-off event, and of a series each occurrence and the row standing
  in for it. Which series an occurrence is of is read from its metadata, but
  only of the rows whose uid could name one of them: an occurrence's suffix
  holds no underscore.
  """
  @spec list_document_rows(integer(), [String.t()]) :: [document_row()]
  def list_document_rows(_calendar_integration_id, []), do: []

  def list_document_rows(calendar_integration_id, document_uids) do
    documents = MapSet.new(document_uids)

    rows =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^calendar_integration_id)
      |> where(
        [e],
        e.uid in ^document_uids or
          fragment("regexp_replace(?, '_[^_]*$', '')", e.uid) in ^document_uids
      )
      |> select([e], %{
        uid: e.uid,
        document_uid: fragment("? ->> 'uid'", e.provider_metadata),
        provider_calendar_id: e.provider_calendar_id,
        provider_event_id: e.provider_event_id,
        synced?: e.sync_state == "synced"
      })
      |> Repo.all()

    for row <- rows, document_uid = document_among(row, documents) do
      %{row | document_uid: document_uid}
    end
  end

  defp document_among(%{uid: uid, document_uid: series_uid}, documents) do
    cond do
      uid in documents -> uid
      series_uid in documents and String.starts_with?(uid, series_uid <> "_") -> series_uid
      true -> nil
    end
  end

  @doc "Every href the CalDAV integrations `integration_ids` cache a row of, each with its integration."
  @spec list_hrefs([integer()]) :: [{integer(), String.t()}]
  def list_hrefs(integration_ids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id in ^integration_ids)
    |> where([e], not is_nil(e.provider_event_id))
    |> distinct(true)
    |> select([e], {e.calendar_integration_id, e.provider_event_id})
    |> Repo.all()
  end
end
