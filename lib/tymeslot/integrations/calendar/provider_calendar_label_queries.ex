defmodule Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries do
  @moduledoc """
  The calendar a cached row is filed under (`provider_calendar_id`): reads
  it, and rewrites it.

  The cache upsert never changes that label on an existing row: it is the
  row's identity, and a partial update that omits it must not re-file the
  row. A sync that knows exactly which calendar its rows come from corrects
  it here instead.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  @doc """
  Files under `calendar_id` the rows of the integration
  `calendar_integration_id` whose uid is in `uids` or whose label is one of
  `stale_labels`. Returns how many rows changed.

  `updated_at` stays as it is. Only the label changes, and a sweep that reads
  it to tell which rows a listing returned (`ProviderCalendarSweepQueries`)
  must still find a row filed under a stale label whose event is gone.
  """
  @spec relabel(pos_integer(), String.t(), [String.t()], [String.t()]) :: non_neg_integer()
  def relabel(calendar_integration_id, calendar_id, uids, stale_labels) do
    {count, _rows} =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^calendar_integration_id)
      |> where([e], e.provider_calendar_id != ^calendar_id)
      |> where([e], e.uid in ^uids or e.provider_calendar_id in ^stale_labels)
      |> Repo.update_all(set: [provider_calendar_id: calendar_id])

    count
  end

  @doc """
  Files the row of the integration `calendar_integration_id` with `uid`
  under `calendar_id` as the copy `provider_event_id` of its event, the one
  that calendar holds. The row counts as written now: a sweep of
  `calendar_id` after a listing begun earlier must not take it for a row that
  listing should have written (`ProviderCalendarSweepQueries`).
  """
  @spec hand_to(pos_integer(), String.t(), String.t(), String.t()) :: non_neg_integer()
  def hand_to(calendar_integration_id, uid, calendar_id, provider_event_id) do
    {count, _rows} =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^calendar_integration_id and e.uid == ^uid)
      |> Repo.update_all(
        set: [
          provider_calendar_id: calendar_id,
          provider_event_id: provider_event_id,
          updated_at: DateTime.utc_now(:microsecond)
        ]
      )

    count
  end

  @doc """
  Where the rows of the integration `calendar_integration_id` with `uids`
  are filed, by uid: the calendar each is filed under and the provider
  event id it was written with.
  """
  @spec filed(pos_integer(), [String.t()]) :: %{
          String.t() => {String.t() | nil, String.t() | nil}
        }
  def filed(_calendar_integration_id, []), do: %{}

  def filed(calendar_integration_id, uids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id and e.uid in ^uids)
    |> select([e], {e.uid, {e.provider_calendar_id, e.provider_event_id}})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The uids the integration `calendar_integration_id` has the events
  `event_ids` cached under, by event id, in the order their rows were made.
  """
  @spec uids_by_event(pos_integer(), [String.t()]) :: %{String.t() => [String.t()]}
  def uids_by_event(_calendar_integration_id, []), do: %{}

  def uids_by_event(calendar_integration_id, event_ids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], e.provider_event_id in ^event_ids)
    |> order_by([e], e.id)
    |> select([e], {e.provider_event_id, e.uid})
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  Where the rows of the integration `calendar_integration_id` with `uids`
  are filed, by uid: the calendar each is filed under and when the row was
  last written.
  """
  @spec filed_since(pos_integer(), [String.t()]) :: %{
          String.t() => {String.t() | nil, DateTime.t()}
        }
  def filed_since(calendar_integration_id, uids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id and e.uid in ^uids)
    |> select([e], {e.uid, {e.provider_calendar_id, e.updated_at}})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Those of the events `event_ids` whose row in the integration
  `calendar_integration_id` has been written since `written_since`, each with
  the calendar the row is filed under.
  """
  @spec written_since(pos_integer(), [String.t()], DateTime.t()) ::
          MapSet.t({String.t(), String.t() | nil})
  def written_since(calendar_integration_id, event_ids, %DateTime{} = written_since) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], e.provider_event_id in ^event_ids and e.updated_at >= ^written_since)
    |> select([e], {e.provider_event_id, e.provider_calendar_id})
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Whether the integration `calendar_integration_id` has a row filed under one
  of `calendar_ids`.
  """
  @spec any_filed_under?(pos_integer(), [String.t()]) :: boolean()
  def any_filed_under?(calendar_integration_id, calendar_ids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where([e], e.provider_calendar_id in ^calendar_ids)
    |> Repo.exists?()
  end

  @doc """
  The rows of the integration `calendar_integration_id` an event removal
  can name: the event with a provider event id in `event_ids`, the
  occurrences of a series with one of them (`recurring_event_id`), and the
  rows with a uid in `uids`. Each as `{uid, calendar it is filed under,
  provider event id}`.
  """
  @spec filed_matching(pos_integer(), [String.t()], [String.t()]) :: [
          {String.t(), String.t() | nil, String.t() | nil}
        ]
  def filed_matching(_calendar_integration_id, [], []), do: []

  def filed_matching(calendar_integration_id, event_ids, uids) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^calendar_integration_id)
    |> where(
      [e],
      e.provider_event_id in ^event_ids or e.recurring_event_id in ^event_ids or
        e.uid in ^uids
    )
    |> select([e], {e.uid, e.provider_calendar_id, e.provider_event_id})
    |> Repo.all()
  end
end
