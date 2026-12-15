defmodule Tymeslot.Integrations.Calendar.Google.CancelledBookings do
  @moduledoc """
  Reconciles the bookings whose events the booking calendar's delta reports
  cancelled.

  A booking is cancelled, and its guest told, when its own event is gone. A
  delta entry need not be that event: the copies of one meeting share their
  `iCalUID`, and mostly their event id too, so a host who removes their
  invitation from the booking calendar produces a cancellation naming a
  booking whose event stands in another calendar. A booking made into
  another calendar (`calendar_path`) is therefore looked up there first, and
  left alone while its event stands.

  When that calendar cannot be read the booking is left alone too: a missed
  cancellation leaves the owner a booking to cancel by hand, a wrong one has
  already told the guest.
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncReconciliation
  alias Tymeslot.Meetings.ExternalCalendar

  @doc """
  Reconciles the meetings linked to `refs`, the events the booking calendar's
  delta reports cancelled, as deleted, but for those whose own event stands
  in another calendar. Leaves the cache alone.
  """
  @spec reconcile(CalendarIntegrationSchema.t(), [SyncReconciliation.deletion_ref()]) :: :ok
  def reconcile(_integration, []), do: :ok

  def reconcile(%CalendarIntegrationSchema{} = integration, refs) do
    identifiers = refs |> ExternalCalendar.calendar_identifier_set() |> MapSet.to_list()

    standing =
      integration.id
      |> ExternalCalendar.list_meetings_by_calendar_identifiers(identifiers)
      |> Map.values()
      |> Enum.uniq_by(& &1.id)
      |> Enum.filter(&stands_elsewhere?(integration, &1))
      |> ExternalCalendar.calendar_identifier_set()

    refs
    |> Enum.reject(&ExternalCalendar.linked_to_calendar_event?(&1, standing))
    |> then(&Sync.reconcile_deletions(integration, &1, delete_cache: false))
  end

  defp stands_elsewhere?(
         integration,
         %{calendar_path: path, provider_event_id: event_id} = meeting
       )
       when is_binary(path) and path != "" and is_binary(event_id) do
    booking_calendar = Defaults.booking_calendar_id(integration)

    not CalendarCopies.same_calendar?(integration, path, booking_calendar) and
      event_stands?(integration, meeting)
  end

  defp stands_elsewhere?(_integration, _meeting), do: false

  defp event_stands?(integration, meeting) do
    api = Config.google_calendar_api_module()

    case api.get_event(integration, meeting.calendar_path, meeting.provider_event_id) do
      {:ok, %{"status" => "cancelled"}} ->
        false

      {:ok, _event} ->
        true

      {:error, type, _message} when type in [:not_found, :gone] ->
        false

      failure ->
        Logger.warning("Could not check a booking's event in its own calendar; leaving it booked",
          calendar_integration_id: integration.id,
          meeting_id: meeting.id,
          error: LogFormat.reason(failure)
        )

        true
    end
  end
end
