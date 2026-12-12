defmodule Tymeslot.Integrations.Calendar.BookingCalendars do
  @moduledoc """
  Where a user's bookings go, for a page listing their connected calendars:
  per integration, the calendars bookings can go to, the one that takes the
  bookings of meeting types naming no calendar, and how many meeting types
  book into each.

  A meeting type that names no calendar books into the default booking
  calendar of the integration `BookingIntegrationResolver` resolves for the
  user, so that integration's default is the only one reported as the
  default: another integration's stored default takes no such booking. A
  meeting type that names an integration names one of its calendars too, and
  is counted against that calendar.
  """

  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.MeetingTypes.BookingCalendar
  alias Tymeslot.Utils.UriUtils

  @typedoc """
  One integration's booking calendars:

    * `:ids` - every calendar bookings can go to, each of which always
      blocks (`Blocking.booking_calendar_ids_by_integration/2`);
    * `:fallback?` - whether meeting types naming no calendar book into this
      integration;
    * `:default_id` - the calendar they book into, when `:fallback?`, else
      `nil`, as it is when the integration has no calendar to book into;
    * `:meeting_types` - how many unarchived meeting types book into each
      calendar, keyed by the id the integration lists it under; a calendar
      none books into is left out.
  """
  @type t :: %{
          ids: [String.t()],
          fallback?: boolean(),
          default_id: String.t() | nil,
          meeting_types: %{String.t() => pos_integer()}
        }

  @doc """
  The booking calendars (`t:t/0`) of each of the user's `integrations`, keyed
  by integration id.
  """
  @spec by_integration(pos_integer(), [CalendarIntegrationSchema.t()]) ::
          %{pos_integer() => t()}
  def by_integration(user_id, integrations) do
    ids = Blocking.booking_calendar_ids_by_integration(user_id, integrations)
    counts = BookingCalendar.destination_counts(user_id)
    fallback_id = fallback_integration_id(user_id)
    unassigned = for {nil, nil, count} <- counts, reduce: 0, do: (sum -> sum + count)

    Map.new(integrations, fn integration ->
      fallback? = integration.id == fallback_id
      default_id = if fallback?, do: List.first(Blocking.default_booking_ids(integration))
      named = for {id, target, count} <- counts, id == integration.id, do: {target, count}

      {integration.id,
       %{
         ids: Map.get(ids, integration.id, []),
         fallback?: fallback?,
         default_id: default_id,
         meeting_types: meeting_types(integration, named, {default_id, unassigned})
       }}
    end)
  end

  defp fallback_integration_id(user_id) do
    case BookingIntegrationResolver.resolve(user_id) do
      %{id: id} -> id
      nil -> nil
    end
  end

  defp meeting_types(integration, named, {default_id, unassigned}) do
    for cal <- integration.calendar_list || [],
        entry = CalendarEntry.normalize(cal),
        count = count(entry.id, named) + if(same?(default_id, entry.id), do: unassigned, else: 0),
        count > 0,
        into: %{},
        do: {entry.id, count}
  end

  defp count(calendar_id, named) do
    for {target, count} <- named, same?(target, calendar_id), reduce: 0, do: (sum -> sum + count)
  end

  defp same?(nil, _calendar_id), do: false
  defp same?(id, calendar_id), do: UriUtils.uri_safe_match?(id, calendar_id)
end
