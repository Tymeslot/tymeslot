defmodule Tymeslot.Integrations.Calendar.Google.CancelledBookings do
  @moduledoc """
  Reconciles the bookings whose events the booking calendar's delta reports
  cancelled.

  A booking is cancelled, and its guest told, when its own event is gone. A
  delta entry need not be that event: the copies of one meeting share their
  `iCalUID`, and mostly their event id too, so a host who removes their
  invitation from the booking calendar produces a cancellation naming a
  booking whose event stands in another calendar. A booking made into
  another calendar (`calendar_path`, or the account's default calendar when
  it names none) is therefore looked up there first, and left alone while its
  event stands.

  When Google fails that lookup for the moment, nothing is reconciled and the
  failure is returned: the delta reports a cancellation once, so the run has
  to read it again rather than move on. When Google refuses the lookup
  outright, the booking is left alone: a missed cancellation leaves the owner
  a booking to cancel by hand, a wrong one has already told the guest.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncReconciliation
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingState

  # The client's failures that pass by themselves.
  @passing_failures [:rate_limited, :network_error, :timeout, :server_error]

  @doc """
  Reconciles the meetings linked to `refs`, the events the booking calendar's
  delta reports cancelled, as deleted, but for those whose own event stands
  in another calendar. Leaves the cache alone. `{:error, reason}`, with nothing
  reconciled, when a lookup failed in a way worth retrying.
  """
  @spec reconcile(CalendarIntegrationSchema.t(), [SyncReconciliation.deletion_ref()]) ::
          :ok | {:error, term()}
  def reconcile(_integration, []), do: :ok

  def reconcile(%CalendarIntegrationSchema{} = integration, refs) do
    identifiers = refs |> ExternalCalendar.calendar_identifier_set() |> MapSet.to_list()

    booked_elsewhere =
      integration.id
      |> ExternalCalendar.list_meetings_by_calendar_identifiers(identifiers)
      |> Map.values()
      |> Enum.uniq_by(& &1.id)
      |> Enum.filter(&booked_elsewhere?(integration, &1))

    with {:ok, meetings} <- standing(booked_elsewhere, integration) do
      standing = ExternalCalendar.calendar_identifier_set(meetings)

      refs
      |> Enum.reject(&ExternalCalendar.linked_to_calendar_event?(&1, standing))
      |> then(&Sync.reconcile_deletions(integration, &1, delete_cache: false))
    end
  end

  # A booking that is over, or whose event is not expected, is not cancelled
  # whatever the lookup says, so none is made for it.
  defp booked_elsewhere?(integration, %{provider_event_id: event_id} = meeting)
       when is_binary(event_id) do
    booking_calendar = Defaults.booking_calendar_id(integration)

    MeetingState.expects_calendar_event?(meeting) and
      DateTime.after?(meeting.end_time, Clock.utc_now()) and
      not CalendarCopies.same_calendar?(integration, calendar_of(meeting), booking_calendar)
  end

  defp booked_elsewhere?(_integration, _meeting), do: false

  # A booking that names no calendar was written to the account's default one.
  defp calendar_of(%{calendar_path: path}) when is_binary(path) and path != "", do: path

  defp calendar_of(_meeting),
    do: Defaults.booking_calendar_id(%{default_booking_calendar_id: nil})

  defp standing(meetings, integration) do
    Enum.reduce_while(meetings, {:ok, []}, fn meeting, {:ok, standing} ->
      case event_stands(integration, meeting) do
        true -> {:cont, {:ok, [meeting | standing]}}
        false -> {:cont, {:ok, standing}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp event_stands(integration, meeting) do
    api = Config.google_calendar_api_module()

    case api.get_event(integration, calendar_of(meeting), meeting.provider_event_id) do
      {:ok, %{"status" => "cancelled"}} ->
        false

      {:ok, _event} ->
        true

      {:error, type, _message} when type in [:not_found, :gone] ->
        false

      {:error, type, _message} when type in @passing_failures ->
        {:error, type}

      {:error, reason} when reason in [:circuit_open, :lock_timeout] ->
        {:error, reason}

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
