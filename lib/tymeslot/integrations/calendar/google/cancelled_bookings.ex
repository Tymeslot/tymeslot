defmodule Tymeslot.Integrations.Calendar.Google.CancelledBookings do
  @moduledoc """
  Reconciles the bookings whose events the booking calendar's delta reports
  cancelled.

  A booking is cancelled, and its guest told, when its own event is gone. A
  delta entry need not say so:

    * An event the host moved to another calendar leaves a cancelled one
      behind. The event is looked for in the account's other calendars
      (`Google.BookedEvent`), and where it is found the booking follows it, so
      that later changes are written there.
    * The copies of one meeting share their `iCalUID`, and mostly their event
      id too, so a host who removes their invitation from the booking calendar
      produces a cancellation naming a booking whose event stands in another
      calendar. A booking made into another calendar (`calendar_path`, or the
      account's default calendar when it names none) is therefore looked up
      there first, and left alone while its event stands.

  ## When Google does not say

  A delta reports a cancellation once, and holding the sync back for one lookup
  would hold back every other change of the account too. So a booking whose
  lookup failed for the moment is handed to
  `Tymeslot.Workers.CheckGoogleBookingWorker`, which asks again until Google
  answers or it gives up (`Google.MissingBookings`), and the run carries on.

  ## Many at once

  Each lookup takes a request per calendar, one after the other. A run goes on
  looking for at most `@lookup_budget_ms` and stops at the first failure that
  may pass, a rate limit among them; the bookings not asked about by then are
  the worker's as well.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.MissingBookings
  alias Tymeslot.Integrations.Calendar.Google.WritableCalendars
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncReconciliation
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Workers.CheckGoogleBookingWorker

  @lookup_budget_ms :timer.minutes(2)

  @doc """
  Reconciles the meetings linked to `refs`, the events the booking calendar's
  delta reports cancelled, as deleted, but for those whose own event stands in
  another calendar. Leaves the cache alone. A booking whose lookup was not
  answered is left as it is, with a check of it queued; `{:error, reason}` when
  one could not be queued, so that the delta has to be read again.

  Calls Google, so never to be called inside a transaction.
  """
  @spec reconcile(CalendarIntegrationSchema.t(), [SyncReconciliation.deletion_ref()]) ::
          :ok | {:error, term()}
  def reconcile(_integration, []), do: :ok

  def reconcile(%CalendarIntegrationSchema{} = integration, refs) do
    bookings = linked_bookings(integration, refs)
    {gone, unanswered} = look_up(integration, bookings)

    kept =
      bookings
      |> Enum.reject(&is_map_key(gone, &1.id))
      |> ExternalCalendar.calendar_identifier_set()

    refs
    |> Enum.reject(&ExternalCalendar.linked_to_calendar_event?(&1, kept))
    |> then(&Sync.reconcile_deletions(integration, &1, delete_cache: false, asked_about: gone))

    queue_checks(integration, unanswered)
  end

  # The bookings a deletion would cancel.
  defp linked_bookings(integration, refs) do
    identifiers = refs |> ExternalCalendar.calendar_identifier_set() |> MapSet.to_list()

    integration.id
    |> ExternalCalendar.list_meetings_by_calendar_identifiers(identifiers)
    |> Map.values()
    |> Enum.uniq_by(& &1.id)
    |> Enum.filter(&CancellationCheck.cancellable?/1)
  end

  # The bookings whose events are gone, by id, each with the event and time
  # asked about (`CalendarEventMapping.missing_notice/1`), and the bookings
  # nothing was learnt of.
  defp look_up(_integration, []), do: {%{}, []}

  defp look_up(integration, bookings) do
    calendars = WritableCalendars.list(integration)
    reported_by = Defaults.booking_calendar_id(integration)
    look_up_each(integration, bookings, calendars, reported_by, deadline(), %{})
  end

  defp deadline, do: Clock.monotonic_ms() + @lookup_budget_ms

  defp look_up_each(_integration, [], _calendars, _reported_by, _deadline, gone), do: {gone, []}

  defp look_up_each(integration, [meeting | rest] = left, calendars, reported_by, deadline, gone) do
    with true <- Clock.monotonic_ms() < deadline,
         answer when answer in [:gone, :stands] <-
           MissingBookings.look_up(integration, meeting, calendars, reported_by: reported_by) do
      gone =
        if answer == :gone,
          do: Map.put(gone, meeting.id, CalendarEventMapping.missing_notice(meeting)),
          else: gone

      look_up_each(integration, rest, calendars, reported_by, deadline, gone)
    else
      _out_of_time_or_unanswered -> {gone, left}
    end
  end

  defp queue_checks(integration, bookings) do
    reported_by = Defaults.booking_calendar_id(integration)

    Enum.reduce_while(bookings, :ok, fn meeting, :ok ->
      :ok = MissingBookings.record_reported(integration, meeting, reported_by)

      case CheckGoogleBookingWorker.enqueue(integration.id, meeting) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end
