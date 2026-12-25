defmodule Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars do
  @moduledoc """
  The busy time of an Outlook integration's blocking calendars that its event
  cache does not hold yet, read live from Graph.

  The cache holds a calendar once its delta feed has been read
  (`Outlook.CalendarFeed`): the default calendar's always, every other
  selected calendar's from the first sync that bootstraps its own feed
  (`CalendarFeed.cached?/2`). Until then, and for as long as Graph refuses
  that read, a reader that publishes busy time from the cache must read the
  calendar live, as the booking page reads every calendar
  (`Shared.MultiCalendarFetch`), or its busy time is published as free.

  A calendar whose read fails is logged and left out: the caller has no way
  to publish "unknown", and the next read asks again.
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Outlook.FeedCalendar
  alias Tymeslot.Integrations.Calendar.Outlook.Provider
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.CalendarReads

  @doc """
  The blocking calendars of `integration` its cache does not hold yet: none
  for an integration that is not Outlook, or that blocks with its default
  calendar alone (nothing selected reads that calendar only), or whose
  other blocking calendars all have a feed read.
  """
  @spec calendars(map()) :: [CalendarEntry.t()]
  def calendars(%{provider: "outlook", calendar_list: calendar_list} = integration) do
    feed_calendar = FeedCalendar.id(integration)

    calendar_list
    |> Selection.blocking_calendars()
    |> Enum.reject(
      &(&1.primary or &1.id in [nil, feed_calendar] or CalendarFeed.cached?(integration, &1.id))
    )
  end

  def calendars(_integration), do: []

  @doc """
  The events of `integration`'s uncached blocking calendars (`calendars/1`)
  between `window_start` and `window_end`, as the sync would cache them, each
  filed under the calendar it was read from.
  """
  @spec events(map(), {DateTime.t(), DateTime.t()}) :: [CalendarEvent.t()]
  def events(integration, {window_start, window_end}) do
    case calendars(integration) do
      [] ->
        []

      calendars ->
        api = Config.outlook_calendar_api_module()

        calendars
        |> CalendarReads.each(
          Provider.concurrent_reads(),
          &api.list_events(integration, &1.id, window_start, window_end)
        )
        |> Enum.flat_map(&normalise(&1, integration))
    end
  end

  defp normalise({{:ok, {:ok, raw_events}}, calendar}, integration) do
    {:ok, events} =
      EventNormaliser.normalise_events(raw_events, %{
        calendar_integration_id: integration.id,
        provider_calendar_id: calendar.id,
        synced_at: DateTime.utc_now()
      })

    events
  end

  defp normalise({{_ran_or_exit, failure}, _calendar}, integration),
    do: unread(integration, failure)

  defp unread(integration, reason) do
    Logger.warning("Outlook calendar could not be read for published busy time",
      calendar_integration_id: integration.id,
      reason: LogFormat.reason(reason)
    )

    []
  end
end
