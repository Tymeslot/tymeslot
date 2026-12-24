defmodule Tymeslot.Integrations.Calendar.MovedEvent do
  @moduledoc """
  Where a booking's event is once its calendar has none at the id the booking
  was given.

  Outlook gives an event another id when it moves to another calendar, so
  there such an answer does not say that the event was deleted: it is looked
  for by its iCalendar UID (`Outlook.BookedEvent`). Any other provider's
  answer is taken as it is.
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Outlook.BookedEvent
  alias Tymeslot.Meetings.MeetingSchema

  @doc """
  Looks for the event of `meeting`, which an update or a delete has just been
  told is not there.

    * `{:moved, event_id, calendar_id}`: it is in another calendar, under
      another id;
    * `:in_place`: it is where the booking has it after all;
    * `:gone`: it was deleted;
    * `:unknown`: its id is gone, and nothing can tell whether the event is,
      since its UID was never learnt or only a guest's copy of it was found;
    * `{:error, reason}`: the search failed, which says nothing of the event.

  May call the provider, so never to be called inside a transaction.
  """
  @spec locate(MeetingSchema.t()) ::
          {:moved, String.t(), String.t()} | :in_place | :gone | :unknown | {:error, term()}
  def locate(%MeetingSchema{provider_event_id: event_id} = meeting) do
    case outlook_integration(meeting) do
      nil ->
        :gone

      integration ->
        ref = %{
          provider_event_id: event_id,
          ical_uid: known_uid(integration, meeting, event_id),
          calendar_id: meeting.calendar_path || integration.default_booking_calendar_id
        }

        integration |> BookedEvent.locate(ref) |> answer(ref)
    end
  end

  defp answer({:ok, {_raw, :in_place}}, _ref), do: :in_place
  defp answer({:ok, {%{"id" => id}, {:moved, calendar_id}}}, _ref), do: {:moved, id, calendar_id}
  defp answer({:error, :not_found}, _ref), do: :gone
  defp answer({:error, :guest_copy}, _ref), do: :unknown
  defp answer({:error, :unconfirmed}, %{ical_uid: nil}), do: :unknown
  defp answer(failure, _ref), do: BookedEvent.search_error(failure)

  @doc """
  The iCalendar UID by which `event_id`, an event `meeting` has or had, is
  found once it has moved. nil when it is not known, or its provider does not
  give a moved event another id.
  """
  @spec ical_uid(MeetingSchema.t(), String.t() | nil) :: String.t() | nil
  def ical_uid(%MeetingSchema{} = meeting, event_id) do
    case outlook_integration(%{meeting | provider_event_id: event_id}) do
      nil -> nil
      integration -> known_uid(integration, meeting, event_id)
    end
  end

  # An event Tymeslot has no id for was never known to be written.
  defp outlook_integration(%{provider_event_id: event_id, calendar_integration_id: id})
       when is_binary(event_id) and event_id != "" and is_integer(id) do
    case CalendarIntegrationQueries.get(id) do
      {:ok, %{provider: "outlook"} = integration} -> integration
      _other_provider_or_gone -> nil
    end
  end

  defp outlook_integration(_meeting), do: nil

  # A booking made before its event's UID was kept has it from the last sync.
  defp known_uid(
         _integration,
         %{provider_event_id: event_id, provider_event_ical_uid: uid},
         event_id
       )
       when is_binary(uid),
       do: uid

  defp known_uid(integration, _meeting, event_id),
    do: integration |> BookedEvent.ical_uids([event_id]) |> Map.get(event_id)
end
