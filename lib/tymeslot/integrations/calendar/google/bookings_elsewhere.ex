defmodule Tymeslot.Integrations.Calendar.Google.BookingsElsewhere do
  @moduledoc """
  Looks after the bookings whose event is not in the booking calendar, once per
  sync: those made into another calendar, and those that followed their event
  there.

  Only the booking calendar's delta reports a cancellation. Another calendar the
  integration shows is listed on each run, and a listing says nothing of what
  has gone; one it does not show is not read at all. So the event of each such
  booking is asked for by its id, in the calendar the booking names:

    * Found, the booking takes its times from it, as it would from a listing.
    * Missing, a check of the booking is queued
      (`Tymeslot.Workers.CheckGoogleBookingWorker`). Tymeslot itself may be
      writing the event anew at that moment, so the check looks a minute later,
      and only what it finds cancels the booking.
    * Without an answer, the booking is left to the next sync.

  ## How much is asked

  An event a listing of this run returned, filed under the booking's own
  calendar, is known to stand and costs no request. Of the others a run asks for
  at most `@max_lookups`, for at most `@lookup_budget_ms`, and stops at the
  first failure that may pass. They are picked at random, so that each has its
  turn within a few runs.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.BookedEvent
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Google.MissingBookings
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Workers.CheckGoogleBookingWorker

  @max_lookups 20
  @lookup_budget_ms :timer.seconds(30)

  @doc """
  Checks the upcoming bookings of `integration` that are in another calendar than
  its booking calendar, but for those whose events the run begun at
  `run_started_at` has listed. A failure is logged, and the next run asks again.

  Calls Google, so never to be called inside a transaction.
  """
  @spec check(CalendarIntegrationSchema.t(), DateTime.t()) :: :ok
  def check(%CalendarIntegrationSchema{} = integration, run_started_at) do
    deadline = Clock.monotonic_ms() + @lookup_budget_ms

    integration
    |> bookings()
    |> reject_listed(integration, run_started_at)
    |> Enum.take_random(@max_lookups)
    |> Enum.reduce_while([], fn meeting, found ->
      if Clock.monotonic_ms() < deadline,
        do: ask(integration, meeting, found),
        else: {:halt, found}
    end)
    |> then(&MissingBookings.reconcile_times(integration, &1))
  end

  defp bookings(integration) do
    booking_calendar = Defaults.booking_calendar_id(integration)
    default_calendar = MissingBookings.calendar_of(%{calendar_path: nil})

    integration.id
    |> ExternalCalendar.list_upcoming_outside_calendars(
      CalendarCopies.labels(integration, booking_calendar),
      default_calendar,
      Clock.utc_now()
    )
    |> Enum.filter(&CancellationCheck.cancellable?/1)
  end

  defp reject_listed([], _integration, _run_started_at), do: []

  defp reject_listed(meetings, integration, run_started_at) do
    event_ids = Enum.map(meetings, & &1.provider_event_id)

    listed =
      ProviderCalendarLabelQueries.written_since(integration.id, event_ids, run_started_at)

    Enum.reject(meetings, fn meeting ->
      own_calendar = MissingBookings.calendar_of(meeting)

      Enum.any?(
        CalendarCopies.labels(integration, own_calendar),
        &MapSet.member?(listed, {meeting.provider_event_id, &1})
      )
    end)
  end

  defp ask(integration, meeting, found) do
    calendar_id = MissingBookings.calendar_of(meeting)
    read_at = DateTime.utc_now(:microsecond)

    case BookedEvent.in_calendar(integration, calendar_id, meeting.provider_event_id) do
      {:ok, event} ->
        {:cont, [{event, calendar_id, read_at} | found]}

      {:error, :not_found} ->
        queue_check(integration, meeting)
        {:cont, found}

      failure ->
        Logger.info("Could not ask for the Google event of a booking in another calendar",
          calendar_integration_id: integration.id,
          meeting_id: meeting.id,
          error: LogFormat.reason(failure)
        )

        if BookedEvent.passing?(failure), do: {:halt, found}, else: {:cont, found}
    end
  end

  defp queue_check(integration, meeting) do
    case CheckGoogleBookingWorker.enqueue_unless_recent(integration.id, meeting) do
      {:ok, _job} ->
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
