defmodule Tymeslot.Integrations.Calendar.BookingCalendars do
  @moduledoc """
  Where a user's bookings go, for a page listing their connected calendars:
  per integration, the calendars bookings can go to, the one that takes the
  bookings of meeting types naming no calendar, and how many meeting types
  book into each.

  A meeting type that names no calendar books into the default booking
  calendar of the integration `BookingIntegrationResolver` resolves for the
  user, so that integration's default is the only one reported as the
  default: another integration's stored default takes no such booking. The
  default can be changed there, and on the integration that would take those
  bookings had it not refused one (`WriteRefusal`), where giving them another
  calendar is what puts it back into use.

  A meeting type that names an integration names one of its calendars too, and
  is counted against that calendar.
  """

  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.WriteRefusal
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
    * `:choosable_ids` - the calendars the owner can make the default
      instead (`default_choosable?/2`);
    * `:meeting_types` - how many unarchived meeting types book into each
      calendar, keyed by the id the integration lists it under; a calendar
      none books into is left out.
  """
  @type t :: %{
          ids: [String.t()],
          fallback?: boolean(),
          default_id: String.t() | nil,
          choosable_ids: [String.t()],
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
    fallback_id = integration_id(BookingIntegrationResolver.resolve(user_id))
    choosable_id = choosable_integration_id(user_id, integrations, fallback_id)
    unassigned = for {nil, nil, count} <- counts, reduce: 0, do: (sum -> sum + count)

    Map.new(integrations, fn integration ->
      fallback? = integration.id == fallback_id
      stored_default_id = List.first(Blocking.default_booking_ids(integration))
      default_id = if fallback?, do: stored_default_id
      choosable? = integration.id in [fallback_id, choosable_id]
      named = for {id, target, count} <- counts, id == integration.id, do: {target, count}

      {integration.id,
       %{
         ids: Map.get(ids, integration.id, []),
         fallback?: fallback?,
         default_id: default_id,
         choosable_ids: if(choosable?, do: other_ids(integration, stored_default_id), else: []),
         meeting_types: meeting_types(integration, named, {default_id, unassigned})
       }}
    end)
  end

  @doc """
  Whether the user can choose which calendar of `integration_id` takes the
  bookings of meeting types naming none: it takes them now, or would had it
  not refused one. On any other the choice would move no booking.
  """
  @spec default_choosable?(pos_integer(), pos_integer()) :: boolean()
  def default_choosable?(user_id, integration_id) do
    integration_id in [
      integration_id(BookingIntegrationResolver.resolve(user_id)),
      integration_id(BookingIntegrationResolver.resolve_past_write_refusal(user_id))
    ]
  end

  # Resolved a second time only for a user it can answer differently for.
  defp choosable_integration_id(user_id, integrations, fallback_id) do
    if Enum.any?(integrations, &WriteRefusal.only_problem?/1),
      do: integration_id(BookingIntegrationResolver.resolve_past_write_refusal(user_id)),
      else: fallback_id
  end

  defp integration_id(%{id: id}), do: id
  defp integration_id(nil), do: nil

  defp other_ids(integration, default_id) do
    for cal <- integration.calendar_list || [],
        entry = CalendarEntry.normalize(cal),
        not same?(default_id, entry.id),
        Blocking.takes_bookings?(integration, entry),
        do: entry.id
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
