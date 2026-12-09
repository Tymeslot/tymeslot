defmodule Tymeslot.Integrations.Calendar.Exchange.IntervalItemQueries do
  @moduledoc """
  Which item each busy interval of an Exchange mailbox comes from.

  `GetUserAvailability` does not say, so a booking's own busy time looks like
  anyone else's, and the booking would stand in its own way: nobody could join
  its group slot, and it could not be moved to a time overlapping its own.

  Taking another event's busy time for the booking's would double-book the
  host, so an interval is matched only where nothing else can be behind it:

    * the mailbox answered exactly one interval with those bounds, of any busy
      type. This also counts an occurrence the item read does not list, as
      older grommunio versions leave out all but a series' first. A row cached
      without a count matches nothing until the next sync.
    * exactly one blocking item of that mailbox's main calendar lies within
      those bounds, and has the same ones. A server answering a shorter event
      inside the booking as part of the booking's interval is covered by this.

  Each mailbox is matched on its own: the login's intervals against the items
  of its main calendar, and those of another person's mailbox against the
  items of that person's calendar (`MainCalendarQueries.interval_calendars/1`).
  One person's busy hour with the same bounds as an item of another mailbox
  says nothing about which item it is.
  """

  import Ecto.Query, warn: false

  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.MainCalendarQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  @busy_only EventRole.busy_only()

  # A booking is never longer, and an item within an interval this short
  # starts on one of two dates.
  @max_seconds 24 * 60 * 60

  @doc """
  The integration's cached `rows` with the item id of each busy interval that
  can be matched as its `provider_event_id`, which is what a booking knows its
  event by. `rows` must hold every interval of the range being read.
  """
  @spec put_item_ids([ProviderCalendarEventSchema.t()], pos_integer()) ::
          [ProviderCalendarEventSchema.t()]
  def put_item_ids(rows, integration_id) do
    item_ids = rows |> single_intervals() |> item_ids(integration_id)

    Enum.map(
      rows,
      &%{&1 | provider_event_id: Map.get(item_ids, &1.uid, &1.provider_event_id)}
    )
  end

  defp item_ids([], _integration_id), do: %{}

  defp item_ids(intervals, integration_id) do
    items = items(integration_id, intervals)

    for interval <- intervals, item_id = item_id(interval, items), into: %{} do
      {interval.uid, item_id}
    end
  end

  # Grouped by mailbox as well as by bounds: the same hour busy in two
  # mailboxes is one interval in each.
  defp single_intervals(rows) do
    rows
    |> Enum.filter(&(&1.role == @busy_only))
    |> Enum.group_by(&{&1.provider_calendar_id, bounds(&1)})
    |> Enum.flat_map(fn
      {{_mailbox, {from, to}}, [%{provider_metadata: %{"count" => 1}} = row]}
      when to - from <= @max_seconds ->
        [row]

      _shared_or_uncounted ->
        []
    end)
  end

  defp item_id(interval, items) do
    {from, to} = bounds(interval)

    within =
      [DateTime.to_date(interval.start_at), DateTime.to_date(interval.end_at)]
      |> Enum.uniq()
      |> Enum.flat_map(&Map.get(items, {interval.provider_calendar_id, &1}, []))
      |> Enum.filter(fn item ->
        {item_from, item_to} = bounds(item)
        item_from >= from and item_to <= to
      end)

    case within do
      [item] -> if bounds(item) == {from, to}, do: item.provider_event_id
      _none_or_several -> nil
    end
  end

  defp bounds(row), do: {DateTime.to_unix(row.start_at), DateTime.to_unix(row.end_at)}

  # The blocking items of every mailbox's main calendar near the intervals,
  # keyed by the calendar that mailbox's intervals are filed under and the
  # date they start on.
  defp items(integration_id, intervals) do
    from = intervals |> Enum.map(& &1.start_at) |> Enum.min(DateTime)
    to = intervals |> Enum.map(& &1.end_at) |> Enum.max(DateTime)

    items =
      ProviderCalendarEventSchema
      |> where([e], e.calendar_integration_id == ^integration_id and e.role != ^@busy_only)
      |> where([e], not e.all_day and e.start_at >= ^from and e.end_at <= ^to)
      |> where([e], e.start_at < e.end_at and e.transparency != "transparent")
      |> where([e], e.status not in ["cancelled", "declined"])
      |> select([e], map(e, [:provider_calendar_id, :provider_event_id, :start_at, :end_at]))
      |> Repo.all()

    mailboxes = MainCalendarQueries.interval_calendars(integration_id)

    items
    |> Enum.filter(&Map.has_key?(mailboxes, &1.provider_calendar_id))
    |> Enum.group_by(
      &{Map.fetch!(mailboxes, &1.provider_calendar_id), DateTime.to_date(&1.start_at)}
    )
  end
end
