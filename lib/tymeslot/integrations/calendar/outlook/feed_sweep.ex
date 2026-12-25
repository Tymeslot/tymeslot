defmodule Tymeslot.Integrations.Calendar.Outlook.FeedSweep do
  @moduledoc """
  Removes the cached events of an Outlook calendar that a complete read of it
  no longer returned.

  A deletion is reported by the delta link that was tracking the calendar, or
  by a change notification. While a link has expired nothing tracks it, and
  the bootstrap that issues the next one returns only what exists, so an event
  deleted in between, on an installation Graph cannot notify, is known by its
  absence alone.

  `sweep/3` runs once every feed of the cycle has been read, not as each feed
  is: an event moved to another calendar is then cached from there, or noted
  as that feed's copy, before its old row goes, and its time is never shown as
  free in between. A row is swept when all of these hold:

    * **it is filed under the calendar read, and overlaps the window read
      inset by a day at each edge**, as in `Google.CacheSweep`.
    * **nothing has written it since the cycle began**, and it holds no local
      change waiting for the server (`ProviderCalendarSweepQueries`). An event
      the read returned but that could not be cached has its row kept
      (`ProviderCalendarSweepQueries.keep/2`).
    * **it is not the event of a live booking nothing has seen to stand**
      (`CalendarEventMapping.seen?/1`). Such an event may have been missing for
      as long as the booking exists, which is no news to act on.

  A swept row is a removal like one Graph reports (`FeedHoldings.remove/3`):
  handed to another feed that holds a copy, else deleted, but for the event of
  a live booking. That one may be in a calendar no feed reads, so a job looks
  for it first, and only its answer cancels the booking
  (`Outlook.MissingBookings`).

  A calendar's first read sweeps nothing: no earlier read put rows there.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar

  @edge_inset_days 1

  @doc """
  Sweeps the calendars of `feeds`, each bootstrapped by the cycle begun at
  `started_at` on `integration`, given as it was then. Always `:ok`: a
  failure is logged, and the weekly bootstrap sweeps again.
  """
  @spec sweep(CalendarIntegrationSchema.t(), [CalendarFeed.t()], DateTime.t()) :: :ok
  def sweep(integration, feeds, started_at) do
    swept =
      feeds
      |> Enum.reject(&is_nil(CalendarFeed.bootstrapped_at(integration, &1)))
      |> Enum.flat_map(&sweep_feed(integration, &1, started_at))

    if swept != [] do
      Sync.invalidate_cache_for_user(integration)
      SyncBroadcast.broadcast_cache_update(integration.user_id, swept)
    end

    :ok
  end

  defp sweep_feed(integration, feed, started_at) do
    removals = integration |> gone(feed, started_at) |> reject_unseen(integration)

    case FeedHoldings.remove(integration, feed, removals) do
      {:ok, []} ->
        []

      {:ok, uids} ->
        Logger.info("Outlook sweep removed events gone from a complete read",
          calendar_integration_id: integration.id,
          swept_count: length(uids)
        )

        uids

      {:error, _reason} ->
        []
    end
  rescue
    error ->
      Logger.error("Outlook sweep of events gone from a calendar failed",
        calendar_integration_id: integration.id,
        error: Exception.message(error)
      )

      []
  end

  defp gone(integration, feed, started_at) do
    {window_start, window_end} = Sync.window()

    ProviderCalendarSweepQueries.list_candidates(
      integration.id,
      CalendarFeed.calendar_id(integration, feed),
      DateTime.add(window_start, @edge_inset_days, :day),
      DateTime.add(window_end, -@edge_inset_days, :day),
      started_at
    )
  end

  defp reject_unseen(candidates, integration) do
    event_ids = for %{provider_event_id: id} when is_binary(id) <- candidates, do: id
    meetings = ExternalCalendar.list_meetings_by_calendar_identifiers(integration.id, event_ids)

    Enum.reject(candidates, fn %{provider_event_id: event_id} ->
      case meetings do
        %{^event_id => meeting} ->
          CancellationCheck.cancellable?(meeting) and not CalendarEventMapping.seen?(meeting)

        _no_booking ->
          false
      end
    end)
  end
end
