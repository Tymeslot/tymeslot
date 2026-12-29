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
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.FormerUidQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries

  @doc """
  `events`, one read of the integration `integration_id`, each with the uid it is
  to be cached under, once no row has any of them under another. Run it under the
  integration cache lock the events are written under.
  """
  @spec settle(pos_integer(), [CalendarEvent.t()]) ::
          {:ok, [CalendarEvent.t()]} | {:error, term()}
  def settle(integration_id, events) do
    event_ids = events |> Enum.map(& &1.provider_event_id) |> Enum.uniq()
    cached = ProviderCalendarLabelQueries.uids_by_event(integration_id, event_ids)
    events = put_uids(events, cached)

    with :ok <- FormerUidQueries.unite(integration_id, claims(events, cached)),
         do: {:ok, events}
  end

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

  # A row already under an event's new uid is that event's from here on, whichever
  # it stood for: the cache has one row per uid, and the write to come fills it.
  defp claims(events, cached) do
    current = MapSet.new(events, & &1.uid)

    for event <- Enum.uniq_by(events, & &1.provider_event_id),
        uid <- Map.get(cached, event.provider_event_id, []),
        uid not in current,
        do: {uid, %{uid: event.uid, recurrence_id: nil, held: nil}}
  end
end
