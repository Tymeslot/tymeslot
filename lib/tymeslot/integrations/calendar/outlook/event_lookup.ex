defmodule Tymeslot.Integrations.Calendar.Outlook.EventLookup do
  @moduledoc """
  Finds one event of an Outlook account on Graph, by its event id and, where
  that id answers no longer, by the iCalendar UID a move keeps.

  Graph gives an event a new id when it moves to another calendar, so a 404
  for the id cannot tell a moved event from a deleted one. The answer is
  `{:error, :not_found}` only when the id is gone and every calendar searched
  answered that it does not hold the event. A 404 to anything else (the list
  of calendars, a calendar's search, an event the search has just found) says
  nothing about the event, and is `{:error, :unconfirmed}`.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.EventAddress

  @typedoc """
  Where the event is: `:in_place` when its own id still answers, else the
  calendar the search found it in.
  """
  @type place :: :in_place | {:moved, String.t() | nil}

  @doc """
  The raw Graph event `ref` names (see `t:Tymeslot.Integrations.Calendar.Provider.event_ref/0`),
  and where it is. Without an `ical_uid` an id that is gone is
  `{:error, :unconfirmed}`.

  An occurrence (`series_master_id`) is gone when its master is still where
  it was. When the master is not, the series is looked up by the master's
  iCalendar UID, and answered in the occurrence's place once found.
  """
  @spec locate(CalendarIntegrationSchema.t() | map(), map()) ::
          {:ok, {map(), place()}} | {:error, :not_found | term()}
  def locate(integration, %{provider_event_id: event_id} = ref) do
    calendar_id = Map.get(ref, :calendar_id)

    case live_event(integration, calendar_id, event_id) do
      {:ok, raw} -> {:ok, {raw, :in_place}}
      {:error, :not_found} -> find_moved(integration, calendar_id, ref)
      error -> error
    end
  end

  # An occurrence lives in its master's calendar.
  defp find_moved(integration, calendar_id, %{series_master_id: master_id} = ref)
       when is_binary(master_id) do
    case live_event(integration, calendar_id, master_id) do
      {:ok, _master} -> {:error, :not_found}
      {:error, :not_found} -> find_by_ical_uid(integration, Map.get(ref, :ical_uid))
      error -> error
    end
  end

  defp find_moved(integration, _calendar_id, ref),
    do: find_by_ical_uid(integration, Map.get(ref, :ical_uid))

  defp find_by_ical_uid(integration, ical_uid) when is_binary(ical_uid) and ical_uid != "" do
    case api_module().find_events_by_ical_uid(integration, ical_uid) do
      {:ok, found} ->
        found
        |> Enum.reject(&(&1["isCancelled"] == true))
        |> Enum.sort_by(&(EventAddress.calendar(integration, &1["calendarId"]) != nil))
        |> read_first(integration)

      failure ->
        unconfirmed(reason(failure))
    end
  end

  defp find_by_ical_uid(_integration, _ical_uid), do: {:error, :unconfirmed}

  # The account's own calendars come first: a colleague invited to the meeting
  # has a copy with its UID in the calendar they share with the account.
  defp read_first([], _integration), do: {:error, :not_found}

  defp read_first([%{"id" => event_id} = moved | _others], integration) do
    calendar_id = moved["calendarId"]

    case read_moved(integration, calendar_id, event_id) do
      {:ok, raw} -> {:ok, {raw, {:moved, calendar_id}}}
      {:error, reason} -> unconfirmed(reason)
    end
  end

  # A calendar the integration has not listed yet may be another person's,
  # which only its own address reaches (`Outlook.EventAddress`).
  defp read_moved(integration, calendar_id, event_id) do
    with {:error, :not_found} when is_binary(calendar_id) <-
           live_event(integration, calendar_id, event_id),
         do: integration |> read_event(calendar_id, event_id) |> live()
  end

  defp live_event(integration, calendar_id, event_id),
    do:
      integration
      |> read_event(EventAddress.calendar(integration, calendar_id), event_id)
      |> live()

  defp read_event(integration, nil, event_id), do: api_module().get_event(integration, event_id)

  defp read_event(integration, address, event_id),
    do: api_module().get_event(integration, event_id, calendar_id: address)

  defp live({:ok, %{"isCancelled" => true}}), do: {:error, :not_found}
  defp live({:ok, raw}), do: {:ok, raw}

  defp live(failure) do
    case reason(failure) do
      :gone -> {:error, :not_found}
      reason -> {:error, reason}
    end
  end

  defp unconfirmed(reason) when reason in [:not_found, :gone], do: {:error, :unconfirmed}
  defp unconfirmed(reason), do: {:error, reason}

  defp reason({:error, type, _message}), do: type
  defp reason({:error, reason}), do: reason

  defp api_module, do: Config.outlook_calendar_api_module()
end
