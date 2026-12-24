defmodule Tymeslot.Integrations.Calendar.Outlook.EventDeletion do
  @moduledoc """
  Deletes an Outlook event, wherever its owner has moved it.

  Graph answers 404 for an event that was deleted and for one that moved to
  another calendar, where it has another id. A delete that names the event's
  iCalendar UID therefore looks for the event by it (`Outlook.BookedEvent`)
  before it counts the event as gone. An event found there is the booking's
  own: a guest's copy of it carries the same UID and is left alone.

  A search that fails is no answer, and its error is returned for the job to
  retry.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.BookedEvent
  alias Tymeslot.Integrations.Calendar.Outlook.EventAddress

  @doc """
  Deletes the event `event_id` of `calendar_id`, or the one it became.

    * `:ical_uid`: the event's iCalendar UID, to look for it by when there is
      none at `event_id`;
    * `:missing`: with `:error`, an event that is not at `event_id` is
      `:not_found`, for a caller that settles what that means itself. Without
      it, an event that is gone counts as deleted.
  """
  @spec delete(CalendarIntegrationSchema.t(), String.t() | nil, String.t(), keyword()) ::
          :ok | {:error, term()} | {:error, atom(), String.t()}
  def delete(integration, calendar_id, event_id, opts) do
    case {opts[:missing], opts[:ical_uid], calendar_id} do
      {:error, _uid, _calendar_id} ->
        api_module().delete_event(integration, calendar_id, event_id, missing: :error)

      {_missing, uid, _calendar_id} when is_binary(uid) and uid != "" ->
        delete_or_follow(integration, %{
          provider_event_id: event_id,
          ical_uid: uid,
          calendar_id: calendar_id
        })

      {_missing, _uid, nil} ->
        api_module().delete_event(integration, event_id)

      {_missing, _uid, _calendar_id} ->
        api_module().delete_event(integration, calendar_id, event_id)
    end
  end

  defp delete_or_follow(integration, %{calendar_id: calendar_id} = ref) do
    with {:error, :not_found, _message} <-
           api_module().delete_event(integration, calendar_id, ref.provider_event_id,
             missing: :error
           ) do
      case BookedEvent.locate(integration, ref) do
        {:ok, {%{"id" => id}, {:moved, found_in}}} ->
          delete_found(integration, found_in, id)

        {:ok, {_event, :in_place}} ->
          delete_found(
            integration,
            EventAddress.calendar(integration, calendar_id),
            ref.provider_event_id
          )

        {:error, gone} when gone in [:not_found, :guest_copy] ->
          :ok

        failure ->
          BookedEvent.search_error(failure)
      end
    end
  end

  # The search has just found it, so a 404 now does not say that it is gone.
  defp delete_found(integration, calendar_id, event_id) do
    with {:error, :not_found, _message} <-
           api_module().delete_event(integration, calendar_id, event_id, missing: :error),
         do: {:error, :event_search_refused}
  end

  defp api_module, do: Config.outlook_calendar_api_module()
end
