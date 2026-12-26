defmodule Tymeslot.Integrations.Calendar.Google.UnlistedBookings do
  @moduledoc """
  Notices, once the booking calendar has been listed in full, the bookings in it
  whose event the listing did not return.

  Google reports a deletion only in a sync-token delta. An event deleted while
  the integration had no token Google accepts is in no delta to come, and the
  listing that replaces the token leaves it out without a word. So the bookings
  the listing should have shown are held against it, and each one it left out
  is checked (`Tymeslot.Workers.CheckGoogleBookingWorker`).

  Being left out cancels nothing by itself. The event may have been moved to
  another calendar, be listed as the occurrences of a series its host made of
  it, or have been written after Google answered. The check asks for it by its
  id, and what Google says then decides (`Google.MissingBookings`).

  Only an event known to have stood is asked for (`CalendarEventMapping.seen?/1`):
  any other may have been deleted long ago. One the listing returned is recorded
  as seen, so that its deletion counts from then on.

  Bookings in other calendars are `Google.BookingsElsewhere`'s.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Google.MissingBookings
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Workers.CheckGoogleBookingWorker

  # Google decides by its own clock and zone which events the window's far edge
  # takes in, as `Google.CacheSweep` allows for too.
  @edge_inset_days 1

  @doc """
  Queues a check of each upcoming booking in the booking calendar of
  `integration` whose event the complete listing cached by the run begun at
  `run_started_at` did not return.
  """
  @spec check(CalendarIntegrationSchema.t(), DateTime.t()) :: :ok
  def check(%CalendarIntegrationSchema{} = integration, run_started_at) do
    {listed, unlisted} =
      integration |> bookings() |> split_listed(integration, run_started_at)

    ExternalCalendar.record_events_found(integration.id, Enum.map(listed, & &1.provider_event_id))

    unlisted
    |> Enum.filter(&CalendarEventMapping.seen?/1)
    |> Enum.each(&queue_check(integration, &1))
  end

  defp bookings(integration) do
    {_window_start, window_end} = Sync.window()
    booking_calendar = Defaults.booking_calendar_id(integration)

    integration.id
    |> ExternalCalendar.list_upcoming_in_calendars(
      CalendarCopies.labels(integration, booking_calendar),
      MissingBookings.default_calendar(),
      {Clock.utc_now(), DateTime.add(window_end, -@edge_inset_days, :day)}
    )
    |> Enum.filter(&CancellationCheck.cancellable?/1)
  end

  @doc """
  Splits `meetings` into those whose event a listing of the run begun at
  `run_started_at` returned, filed under the booking's own calendar, and the
  others.
  """
  @spec split_listed([MeetingSchema.t()], CalendarIntegrationSchema.t(), DateTime.t()) ::
          {[MeetingSchema.t()], [MeetingSchema.t()]}
  def split_listed([], _integration, _run_started_at), do: {[], []}

  def split_listed(meetings, integration, run_started_at) do
    event_ids = Enum.map(meetings, & &1.provider_event_id)

    listed =
      ProviderCalendarLabelQueries.written_since(integration.id, event_ids, run_started_at)

    Enum.split_with(meetings, fn meeting ->
      own_calendar = MissingBookings.calendar_of(meeting)

      Enum.any?(
        CalendarCopies.labels(integration, own_calendar),
        &MapSet.member?(listed, {meeting.provider_event_id, &1})
      )
    end)
  end

  @doc """
  Queues a check of the event of `meeting`, unless one was made of late. A
  failure is logged, and the event asked for when it is next found missing:
  here that takes another full listing (`Google.FullListing`).
  """
  @spec queue_check(CalendarIntegrationSchema.t(), MeetingSchema.t()) :: :ok
  def queue_check(integration, meeting) do
    case CheckGoogleBookingWorker.enqueue_unless_recent(integration.id, meeting) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not queue a check of a booking's missing Google event",
          calendar_integration_id: integration.id,
          meeting_id: meeting.id,
          error: LogFormat.reason(reason)
        )
    end
  end
end
