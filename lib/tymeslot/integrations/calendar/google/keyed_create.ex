defmodule Tymeslot.Integrations.Calendar.Google.KeyedCreate do
  @moduledoc """
  Creates a Google event so that sending the same create again never leaves a
  second one.

  Google writes a new event under the id it is given, which is derived from
  the event's UID, and answers 409 when the calendar already has that id. A
  create that carries a `:creation_key`
  (`Tymeslot.Meetings.CalendarEventMapping.with_creation_key/2`) reads that as
  its own event, written by an earlier attempt whose answer never arrived or by
  a job running beside this one: the event is brought up to date and returned
  as the created one, so the booking is linked to it.

  An event deleted in Google keeps its id, as a cancelled event, so a booking
  whose event the host deleted cannot be written under that id again. It is
  created under one derived from the creation key instead, which stays the same
  when this create is repeated and changes with the event being replaced. Only
  when that id belongs to a deleted event too is Google left to choose.

  Without a key nothing says whose event holds the id, and the create is
  refused.
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPIBehaviour
  alias Tymeslot.Integrations.Calendar.Google.EventMapper

  @type result :: {:ok, map()} | CalendarAPIBehaviour.api_error() | {:error, term()}

  @doc """
  Creates `event_data` in `calendar_id` through `api`, or takes over the event
  an earlier attempt at the same create left there.
  """
  @spec create_event(module(), CalendarIntegrationSchema.t(), String.t(), map()) :: result()
  def create_event(api, integration, calendar_id, event_data) do
    insert({api, integration, calendar_id}, event_data, spare_ids(event_data))
  end

  defp spare_ids(%{creation_key: key}) when is_binary(key), do: [derived_id(key), nil]
  defp spare_ids(_event_data), do: :none

  defp insert({api, integration, calendar_id} = target, event_data, spare_ids) do
    case api.create_event(integration, calendar_id, event_data) do
      {:error, :already_exists, message} when spare_ids in [:none, []] ->
        {:error, :refused, message}

      {:error, :already_exists, _message} ->
        take_over(target, event_data, spare_ids)

      result ->
        result
    end
  end

  defp take_over({api, integration, calendar_id} = target, event_data, spare_ids) do
    with {:ok, event} <- live_event(target, event_data[:uid]),
         {:ok, updated} <-
           api.update_event(
             integration,
             calendar_id,
             event["id"],
             keep_conference(event_data, event)
           ) do
      {:ok, updated}
    else
      {:error, gone, _message} when gone in [:not_found, :gone] ->
        [id | rest] = spare_ids
        insert(target, Map.put(event_data, :uid, id), rest)

      error ->
        error
    end
  end

  defp live_event({api, integration, calendar_id}, uid) do
    google_id = EventMapper.uuid_to_google_event_id(uid)

    case api.get_event(integration, calendar_id, google_id) do
      {:ok, %{"status" => "cancelled"}} -> {:error, :gone, "Event deleted"}
      result -> result
    end
  end

  # The earlier attempt asked for a Meet with the event. Asking again would
  # give the event another one, with another link.
  defp keep_conference(event_data, %{"conferenceData" => %{}}),
    do: Map.delete(event_data, :conference_data)

  defp keep_conference(event_data, _event), do: event_data

  # Google takes 5 to 1024 characters of base32hex for an id.
  defp derived_id(key),
    do: :sha256 |> :crypto.hash(key) |> Base.hex_encode32(case: :lower, padding: false)
end
