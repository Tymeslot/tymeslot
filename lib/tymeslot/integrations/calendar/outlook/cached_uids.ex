defmodule Tymeslot.Integrations.Calendar.Outlook.CachedUids do
  @moduledoc """
  The uid each Outlook event is cached under, so that an event has one row
  however Graph gives it.

  An event is cached under its iCalendar UID, but Graph's delta lists an
  occurrence never changed on its own without one (`Outlook.OccurrenceStubs`),
  and such an occurrence is cached under its Graph id. The same id comes with
  the UID once the occurrence is changed on its own, or is read by that id for a
  change notification, and may come without it again at the next full read.

  So a row is matched to its event by the Graph id both ways: an event
  without a UID takes the one its id is already cached under, and a row its id
  has under another uid becomes the event's row, or is merged into the one it has
  (`FormerUidQueries.unite/2`). A changed occurrence given another id is a new
  event here, and its old row goes with the removal Graph reports.

  The row under an event's UID may be another event: the copy of the same
  meeting in another calendar (`Outlook.FeedHoldings`). An event that leaves the
  row to that copy loses the row under its Graph id, so that the date is shown
  once, but nothing kept for it goes to the other copy: a delete waiting for a
  colleague's event would otherwise take the account's own.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries

  @typedoc """
  Whether the event is to take the row under its uid from another event, given
  the calendar and event id that row is filed with.
  """
  @type takes_row :: (CalendarEvent.t(), {String.t() | nil, String.t() | nil} -> boolean())

  @doc """
  `events`, one read of the integration `integration_id`, each with the uid it is
  to be cached under, once no row has any of them under another. Run it under the
  integration cache lock the events are written under.
  """
  @spec settle(pos_integer(), [CalendarEvent.t()], takes_row()) ::
          {:ok, [CalendarEvent.t()]} | {:error, term()}
  def settle(integration_id, events, takes_row?) do
    event_ids = events |> Enum.map(& &1.provider_event_id) |> Enum.uniq()
    cached = ProviderCalendarLabelQueries.uids_by_event(integration_id, event_ids)
    events = put_uids(events, cached)
    renamed = renamed(events, cached)
    uids = Enum.map(renamed, fn {_former_uid, event} -> event.uid end)
    filed = ProviderCalendarLabelQueries.filed(integration_id, uids)

    {left, kept} =
      Enum.split_with(renamed, fn {_former_uid, event} ->
        left_to_another?(event, filed[event.uid], takes_row?)
      end)

    ProviderCalendarEventQueries.delete_by_uids(integration_id, Enum.map(left, &elem(&1, 0)))

    with :ok <- FormerUidQueries.unite(integration_id, Enum.map(kept, &claim/1)),
         do: {:ok, events}
  end

  defp left_to_another?(_event, nil, _takes_row?), do: false
  defp left_to_another?(%{provider_event_id: id}, {_calendar, id}, _takes_row?), do: false
  defp left_to_another?(event, filed, takes_row?), do: not takes_row?.(event, filed)

  defp claim({former_uid, event}),
    do: {former_uid, %{uid: event.uid, recurrence_id: nil, held: nil}}

  # The uid Graph states for an event, or the one it is cached under, unless
  # Graph now gives that to another event of the read.
  defp put_uids(events, cached) do
    stated =
      for %{uid: uid, provider_event_id: id} <- events, uid != id, into: %{}, do: {id, uid}

    taken = stated |> Map.values() |> MapSet.new()

    Enum.map(events, fn %{provider_event_id: id} = event ->
      known = Enum.find(Map.get(cached, id, []), &(&1 != id and &1 not in taken))
      %{event | uid: stated[id] || known || event.uid}
    end)
  end

  # Each event with a row under another uid, with that uid. A row already under
  # the uid of an event of the read is that event's from here on, whichever it
  # stood for: the cache has one row per uid, and the write to come fills it.
  defp renamed(events, cached) do
    current = MapSet.new(events, & &1.uid)

    for event <- Enum.uniq_by(events, & &1.provider_event_id),
        uid <- Map.get(cached, event.provider_event_id, []),
        uid not in current,
        do: {uid, event}
  end
end
