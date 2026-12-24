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
  Another person's calendar refusing it is only logged, and so is one that is
  no longer listed not being asked: the host most often deleted the event
  themselves, and is not to be told at every turn that it could not be. The
  same goes for the search by the mark where Graph refuses its filter.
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
      it, an event that is gone counts as deleted.
  """
  @spec delete(CalendarIntegrationSchema.t(), String.t() | nil, String.t(), keyword()) ::
          :ok | {:error, term()} | {:error, atom(), String.t()}
  def delete(integration, calendar_id, event_id, opts) do
    ref = %{provider_event_id: event_id, ical_uid: opts[:ical_uid], calendar_id: calendar_id}

    if opts[:missing] == :error do
      delete_at(integration, calendar_id, event_id)
    else
      with known when known in [:ok, :gone] <- delete_known(integration, ref),
           created when created in [:ok, :gone] <-
             delete_created(integration, opts[:creation_key]),
           do: :ok
    end
  end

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
    integration
    |> search(&api_module().find_events_by_ical_uid(&1, uid, shared_refusals: :ignore))
    |> delete_first(integration)
  end

  defp delete_moved(_integration, _ref), do: :gone

  defp delete_created(integration, creation_key) when is_binary(creation_key) do
    with {:ok, events} <-
           search(integration, &api_module().find_created_events(&1, creation_key)),
         do: delete_each(integration, events)
  end

  defp delete_created(_integration, _no_key), do: :gone

  # More than one when the booking moved between two creates that both lost
  # their answers.
  defp delete_each(integration, events) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
      case delete_found(integration, event["calendarId"], event["id"]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The events `find` finds that are the account's to delete.
  defp search(integration, find) do
    case CalendarCircuitBreaker.with_breaker(:outlook, [quiet: true], fn -> find.(integration) end) do
      {:ok, found} ->
        {:ok,
         Enum.reject(
           found,
           &(&1["isCancelled"] == true or
               BookedEvent.guest_copy?(integration, &1, &1["calendarId"]))
         )}

      failure ->
        BookedEvent.search_error(failure)
    end
  end

  # The account's own calendars come first (`Outlook.EventLookup`).
  defp delete_first({:ok, []}, _integration), do: :gone

  defp delete_first({:ok, found}, integration) do
    event = Enum.min_by(found, &(EventAddress.calendar(integration, &1["calendarId"]) != nil))
    delete_found(integration, event["calendarId"], event["id"])
  end

  defp delete_first(error, _integration), do: error

  # The search has just found it, so a 404 now does not say that it is gone.
  defp delete_found(integration, calendar_id, event_id) do
    with {:error, :not_found, _message} <-
           api_module().delete_event(integration, calendar_id, event_id),
         do: {:error, :event_search_refused}
  end

  defp api_module, do: Config.outlook_calendar_api_module()
end
