defmodule Tymeslot.Integrations.Calendar.Outlook.EventDeletion do
  @moduledoc """
  Deletes an Outlook event that may not be at the id Tymeslot has for it.

  Graph answers 404 for an event that was deleted and for one that moved to
  another calendar, where it has another id. A delete that names the event's
  iCalendar UID therefore looks for the event by it before it counts the event
  as gone. An event found there is the booking's own: a guest's copy of it
  carries the same UID and is left alone (`Outlook.BookedEvent`).

  An event whose create lost its answer has no id Tymeslot could know. It is
  looked for by the mark its create put on it
  (`CalendarAPI.find_created_events/2`), and only an event that carries the
  mark, and is no guest's copy, is deleted. One written without a mark cannot
  be found.

  A search that fails for the moment is no answer, nor is one of the account's
  own calendars refusing it, and the error is returned for the job to retry.
  Where nothing can tell whether the event is gone, the deletion ends all the
  same: the host most often deleted the event themselves, and is not to be told
  at every turn that it could not be. That is so when another person's calendar
  refuses the search, the calendar booked into is no longer listed, the event's
  UID is not known, or only a guest's copy is found. A caller that must not take
  such an event for deleted asks with `:unproven`. The refusal of a search by
  the mark is only logged.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Outlook.BookedEvent
  alias Tymeslot.Integrations.Calendar.Outlook.EventAddress

  @doc """
  Deletes the event `event_id` of `calendar_id`, or the one it became.

    * `:ical_uid`: the event's iCalendar UID, to look for it by when there is
      none at `event_id`;
    * `:creation_key`: the key of a create that may have written an event
      without its id becoming known: the booking's first, or one to replace the
      event at `event_id`. What it wrote is deleted as well;
    * `:missing`: with `:error`, an event that is not at `event_id` is
      `:not_found`, for a caller that settles what that means itself. Without
      it, an event that is gone counts as deleted;
    * `:unproven`: with `:error`, an event nothing was found of, but that is
      not proven gone either, is `:event_absence_unproven` rather than `:ok`.
  """
  @spec delete(CalendarIntegrationSchema.t(), String.t() | nil, String.t(), keyword()) ::
          :ok | {:error, term()} | {:error, atom(), String.t()}
  def delete(integration, calendar_id, event_id, opts) do
    ref = %{provider_event_id: event_id, ical_uid: opts[:ical_uid], calendar_id: calendar_id}

    if opts[:missing] == :error do
      delete_at(integration, calendar_id, event_id)
    else
      with known when known in [:ok, :gone, :unproven] <-
             integration |> delete_known(ref) |> confirm(integration, ref, opts[:unproven]),
           created when created in [:ok, :gone] <-
             delete_created(integration, opts[:creation_key]),
           do: if(known == :unproven, do: {:error, :event_absence_unproven}, else: :ok)
    end
  end

  # Only a caller that asks is told, and only for it are the calendars listed.
  defp confirm(:unproven, _integration, _ref, asked) when asked != :error, do: :gone

  defp confirm(:gone, integration, %{calendar_id: calendar_id, provider_event_id: id}, :error) do
    cond do
      # Never written, as far as Tymeslot knows.
      EventAddress.own_uid?(id) -> :gone
      match?({:error, :not_found}, BookedEvent.confirm_absence(integration, calendar_id)) -> :gone
      true -> :unproven
    end
  end

  defp confirm(answer, _integration, _ref, _asked), do: answer

  defp delete_known(integration, ref),
    do: with(:gone <- delete_by_id(integration, ref), do: delete_moved(integration, ref))

  defp delete_by_id(integration, %{provider_event_id: event_id, calendar_id: calendar_id}) do
    with {:error, :not_found, _message} <- delete_at(integration, calendar_id, event_id),
         do: :gone
  end

  defp delete_at(integration, calendar_id, event_id) do
    if EventAddress.own_uid?(event_id),
      do: {:error, :not_found, "No Outlook event has a booking's own UID for its id"},
      else: api_module().delete_event(integration, calendar_id, event_id)
  end

  defp delete_moved(integration, %{ical_uid: uid}) when is_binary(uid) and uid != "" do
    case search(
           integration,
           &api_module().find_events_by_ical_uid(&1, uid, shared_refusals: :name)
         ) do
      {:ok, []} -> :gone
      {:ok, found} -> found |> own_events(integration) |> delete_first(integration)
      {:error, :shared_calendar_refused} -> :unproven
      error -> error
    end
  end

  defp delete_moved(_integration, %{provider_event_id: event_id}),
    do: if(EventAddress.own_uid?(event_id), do: :gone, else: :unproven)

  defp delete_created(integration, creation_key) when is_binary(creation_key) do
    with {:ok, events} <-
           search(integration, &api_module().find_created_events(&1, creation_key)),
         do: events |> own_events(integration) |> delete_each(integration)
  end

  defp delete_created(_integration, _no_key), do: :gone

  # More than one when the booking moved between two creates that both lost
  # their answers.
  defp delete_each(events, integration) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
      case delete_found(integration, event["calendarId"], event["id"]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp search(integration, find) do
    case CalendarCircuitBreaker.with_breaker(:outlook, [quiet: true], fn -> find.(integration) end) do
      {:ok, found} -> {:ok, Enum.reject(found, &(&1["isCancelled"] == true))}
      failure -> BookedEvent.search_error(failure)
    end
  end

  # Those of the events found that are the account's to delete.
  defp own_events(found, integration),
    do: Enum.reject(found, &BookedEvent.guest_copy?(integration, &1, &1["calendarId"]))

  # Only guests' copies were found.
  defp delete_first([], _integration), do: :unproven

  # The account's own calendars come first (`Outlook.EventLookup`).
  defp delete_first(found, integration) do
    event = Enum.min_by(found, &(EventAddress.calendar(integration, &1["calendarId"]) != nil))
    delete_found(integration, event["calendarId"], event["id"])
  end

  # The search has just found it, so a 404 now does not say that it is gone.
  defp delete_found(integration, calendar_id, event_id) do
    with {:error, :not_found, _message} <-
           api_module().delete_event(integration, calendar_id, event_id),
         do: {:error, :event_search_refused}
  end

  defp api_module, do: Config.outlook_calendar_api_module()
end
