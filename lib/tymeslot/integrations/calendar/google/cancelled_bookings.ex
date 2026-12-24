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

  A lookup that fails for the moment leaves its booking alone, and the failure
  is returned: the delta reports a cancellation once, so the run has to read it
  again rather than move on.

  A lookup Google refuses outright leaves the booking standing for good: a
  missed cancellation leaves the host a booking to cancel by hand, a wrong one
  has already told the guest. The host is told when the event is gone from the
  calendar it was in and only the search for it was refused.

  ## Many at once

  Each lookup takes a request per calendar, one after the other. A run goes on
  looking for at most `@lookup_budget_ms` and stops at the first failure that
  may pass, a rate limit among them. What it has answered by then is settled,
  so a run that reads the same delta again has less to ask: a cancelled booking
  is not looked up, and one that followed its event is asked about in that
  event's calendar alone. The bookings are taken in random order, so that one
  whose lookup keeps failing cannot keep the others from their turn.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.BookedEvent
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Google.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Google.WritableCalendars
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncReconciliation
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar

  @lookup_budget_ms :timer.minutes(2)

  @doc """
  Reconciles the meetings linked to `refs`, the events the booking calendar's
  delta reports cancelled, as deleted, but for those whose own event stands in
  another calendar. Leaves the cache alone. `{:error, reason}` when a lookup
  failed in a way worth retrying, or was not made for want of time; its booking
  is left as it is, and the others are reconciled.

  Calls Google, so never to be called inside a transaction.
  """
  @spec reconcile(CalendarIntegrationSchema.t(), [SyncReconciliation.deletion_ref()]) ::
          :ok | {:error, term()}
  def reconcile(_integration, []), do: :ok

  def reconcile(%CalendarIntegrationSchema{} = integration, refs) do
    bookings = linked_bookings(integration, refs)
    {gone, result} = look_up(integration, bookings)

    kept =
      bookings
      |> Enum.reject(&MapSet.member?(gone, &1.id))
      |> ExternalCalendar.calendar_identifier_set()

    refs
    |> Enum.reject(&ExternalCalendar.linked_to_calendar_event?(&1, kept))
    |> then(&Sync.reconcile_deletions(integration, &1, delete_cache: false))

    result
  end

  # The bookings a deletion would cancel.
  defp linked_bookings(integration, refs) do
    identifiers = refs |> ExternalCalendar.calendar_identifier_set() |> MapSet.to_list()

    integration.id
    |> ExternalCalendar.list_meetings_by_calendar_identifiers(identifiers)
    |> Map.values()
    |> Enum.uniq_by(& &1.id)
    |> Enum.filter(&CancellationCheck.cancellable?/1)
    |> Enum.shuffle()
  end

  # The ids of the bookings whose events are gone, and whether every booking
  # was answered for.
  defp look_up(_integration, []), do: {MapSet.new(), :ok}

  defp look_up(integration, bookings) do
    calendars = WritableCalendars.list(integration)
    deadline = Clock.monotonic_ms() + @lookup_budget_ms

    Enum.reduce_while(bookings, {MapSet.new(), :ok}, fn meeting, {gone, :ok} ->
      with true <- Clock.monotonic_ms() < deadline,
           answer when answer in [:gone, :stands] <- look_up(integration, calendars, meeting) do
        {:cont, {if(answer == :gone, do: MapSet.put(gone, meeting.id), else: gone), :ok}}
      else
        false -> {:halt, {gone, {:error, :cancelled_bookings_not_all_looked_up}}}
        {:error, _reason} = error -> {:halt, {gone, error}}
      end
    end)
  end

  defp look_up(integration, calendars, meeting) do
    booking_calendar = Defaults.booking_calendar_id(integration)
    own_calendar = calendar_of(meeting)

    # The booking calendar has just said that it has no such event.
    in_own_calendar =
      if CalendarCopies.same_calendar?(integration, own_calendar, booking_calendar),
        do: {:error, :not_found},
        else: BookedEvent.in_calendar(integration, own_calendar, event_id(meeting))

    case in_own_calendar do
      {:ok, _event} ->
        :stands

      {:error, :not_found} ->
        search(integration, calendars, meeting, [own_calendar, booking_calendar])

      # Its event may well stand there, so there is nothing to tell the host.
      failure ->
        failed_lookup(integration, meeting, failure, fn -> :ok end)
    end
  end

  # A booking that names no calendar was written to the account's default one.
  defp calendar_of(%{calendar_path: path}) when is_binary(path) and path != "", do: path

  defp calendar_of(_meeting),
    do: Defaults.booking_calendar_id(%{default_booking_calendar_id: nil})

  defp event_id(meeting), do: CalendarEventMapping.event_identifier(meeting)

  defp search(integration, calendars, meeting, asked) do
    with {:ok, calendars} <- calendars,
         {:ok, {event, calendar_id}} <-
           BookedEvent.elsewhere(integration, calendars, event_id(meeting), asked) do
      follow(integration, meeting, event, calendar_id)
      :stands
    else
      {:error, :not_found} ->
        :gone

      failure ->
        failed_lookup(integration, meeting, failure, fn ->
          ExternalCalendar.notify_event_missing(meeting)
        end)
    end
  end

  # The calendar moved into may not be synced, so a change of time made along
  # with the move is reconciled here.
  defp follow(integration, meeting, event, calendar_id) do
    :ok = ExternalCalendar.record_moved_event(meeting, event["id"], calendar_id)

    Logger.info("A booking's Google event is in another calendar; keeping the booking",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id
    )

    {:ok, events} =
      EventNormaliser.normalise_events([event], %{
        calendar_integration_id: integration.id,
        provider_calendar_id: calendar_id,
        synced_at: DateTime.utc_now(:microsecond)
      })

    Sync.post_commit_reconciliation(integration, events)
  end

  defp failed_lookup(integration, meeting, failure, tell_host) do
    if BookedEvent.passing?(failure) do
      {:error, elem(failure, 1)}
    else
      Logger.warning("Could not look up a booking's cancelled Google event; leaving it booked",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(failure)
      )

      tell_host.()
      :stands
    end
  end
end
