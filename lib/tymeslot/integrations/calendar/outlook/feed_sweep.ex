defmodule Tymeslot.Integrations.Calendar.Outlook.FeedSweep do
  @moduledoc """
  Removes the cached events of an Outlook calendar that a complete read of it
  no longer returned.

  A deletion is reported by the delta link that was tracking the calendar, or
  by a change notification. While a link has expired nothing tracks it, and
  the bootstrap that issues the next one returns only what exists, so an event
  deleted in between, on an installation Graph cannot notify, is known by its
  absence alone.

  `sweep/4` runs at the end of a cycle, not as each feed is read: an event moved
  to another calendar is then cached from there, or noted as that feed's copy,
  before its old row goes, and its time is never shown as free in between. A row
  is swept when all of these hold:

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

  ## While a calendar cannot be read

  An event missing from one calendar may have moved to another, so rows go only
  after a cycle that read every selected calendar. Until one does, the sweep is
  owed (`CalendarFeed.unswept_since/2`), and the rows stay as they are: a time
  shown busy too long does less harm than a busy one shown as free. Only the
  events of bookings are looked for at once, since the job asks every calendar
  itself.

  A calendar that is never read again must not keep the others from being swept
  for good. `@longest_wait_days` after the read, a sweep still owed is made
  without it. The events of that calendar are not shown by then either, moved
  there or not. The default calendar is waited for without end: when it cannot be
  read the sync itself fails, which its owner is told of.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingSchema

  @edge_inset_days 1

  @longest_wait_days 3

  @doc """
  Sweeps after a cycle begun at `started_at` on `integration`, given as it was
  then, that bootstrapped the calendars of `bootstrapped` and did not read those
  of `unread`: the calendars just bootstrapped, and those an earlier cycle left
  owing a sweep. Always `:ok`: a failure is logged, and the weekly bootstrap
  sweeps again.
  """
  @spec sweep(
          CalendarIntegrationSchema.t(),
          [CalendarFeed.t()],
          [CalendarFeed.t()],
          DateTime.t()
        ) :: :ok
  def sweep(integration, bootstrapped, unread, started_at) do
    swept =
      integration
      |> owed(bootstrapped, started_at)
      |> Enum.flat_map(fn {feed, read_at} ->
        cond do
          unread == [] ->
            sweep_feed(integration, feed, read_at)

          :default not in unread and overdue?(read_at, started_at) ->
            Logger.warning("Outlook sweep made without the calendars that cannot be read",
              calendar_integration_id: integration.id,
              unread_count: length(unread)
            )

            sweep_feed(integration, feed, read_at)

          true ->
            put_off(integration, feed, read_at, read_at == started_at)
        end
      end)

    if swept != [] do
      Sync.invalidate_cache_for_user(integration)
      SyncBroadcast.broadcast_cache_update(integration.user_id, swept)
    end

    :ok
  end

  # The calendars to be swept, each with when the read that told what is gone
  # from it began: this cycle's, or an earlier one's.
  defp owed(integration, bootstrapped, started_at) do
    for feed <- [:default | CalendarFeed.calendar_feeds(integration)],
        read_at = read_at(integration, feed, feed in bootstrapped, started_at),
        do: {feed, read_at}
  end

  defp read_at(integration, feed, true = _bootstrapped, started_at),
    do: if(CalendarFeed.bootstrapped_at(integration, feed), do: started_at)

  defp read_at(integration, feed, false, _started_at),
    do: CalendarFeed.unswept_since(integration, feed)

  defp overdue?(read_at, now), do: DateTime.diff(now, read_at, :day) >= @longest_wait_days

  # The bookings' events are looked for once, by the cycle that missed them.
  defp put_off(_integration, _feed, _read_at, false = _just_read), do: []

  defp put_off(integration, feed, read_at, true) do
    Logger.info("Outlook sweep put off until every calendar has been read",
      calendar_integration_id: integration.id
    )

    CalendarFeed.store_unswept(integration, feed, read_at)
    remove(integration, feed, fn -> integration |> gone(feed, read_at) |> booked() end)
  end

  defp sweep_feed(integration, feed, read_at) do
    swept =
      remove(integration, feed, fn ->
        integration |> gone(feed, read_at) |> Enum.map(fn {event, _meeting} -> event end)
      end)

    if CalendarFeed.unswept_since(integration, feed),
      do: CalendarFeed.store_unswept(integration, feed, nil)

    swept
  end

  defp remove(integration, feed, list_gone) do
    case FeedHoldings.remove(integration, feed, list_gone.()) do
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

  # The events the read begun at `read_at` did not return, each with the live
  # booking it is of, or nil.
  defp gone(integration, feed, read_at) do
    {window_start, window_end} = Sync.window(read_at)

    integration.id
    |> ProviderCalendarSweepQueries.list_candidates(
      CalendarFeed.calendar_id(integration, feed),
      DateTime.add(window_start, @edge_inset_days, :day),
      DateTime.add(window_end, -@edge_inset_days, :day),
      read_at
    )
    |> leave_event_written_since(integration, read_at)
    |> with_booking(integration)
    |> Enum.reject(fn {_event, meeting} -> meeting && not CalendarEventMapping.seen?(meeting) end)
  end

  # A removal by id reaches every row of the event. When another of them has been
  # written since, the event stands, and only this row goes, by its uid.
  defp leave_event_written_since(candidates, integration, read_at) do
    event_ids = for %{provider_event_id: id} when is_binary(id) <- candidates, do: id

    written =
      integration.id
      |> ProviderCalendarLabelQueries.written_since(event_ids, read_at)
      |> MapSet.new(fn {event_id, _calendar} -> event_id end)

    Enum.map(candidates, fn candidate ->
      if candidate.provider_event_id in written,
        do: %{candidate | provider_event_id: nil},
        else: candidate
    end)
  end

  defp booked(gone), do: for({event, %MeetingSchema{}} <- gone, do: event)

  defp with_booking(candidates, integration) do
    event_ids = for %{provider_event_id: id} when is_binary(id) <- candidates, do: id
    meetings = ExternalCalendar.list_meetings_by_calendar_identifiers(integration.id, event_ids)

    Enum.map(candidates, fn %{provider_event_id: event_id} = event ->
      meeting = meetings[event_id]
      {event, if(meeting && CancellationCheck.cancellable?(meeting), do: meeting)}
    end)
  end
end
