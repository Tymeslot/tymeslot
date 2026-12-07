defmodule Tymeslot.Availability.Offer.HostCalendar do
  @moduledoc """
  How `Tymeslot.Availability.Offer` reads the host's calendar events.

  The provider fetch behind this is window-shaped, not month-shaped:
  `Events.get_calendar_events/3` ignores the date it is given and always asks
  for `today .. today + advance_booking_days`. Folding it under a key built
  from the 42-day *display* range would therefore store the same event list
  once per rendered month and guarantee a miss for anything that moves the
  calendar, worst of all the next-available forward search, which re-enters
  `days_in_range/4` once per hop and would otherwise buy an identical round
  trip to the host's calendar each time, on exactly the fully booked hosts
  the search exists to help.

  So the events get their own entry (`booking_window/2`), keyed on the user
  alone because that is the fetch's entire input. The folded map keeps its
  display-range key: the fold is what actually differs between hops. A date
  click reads the same entry, so picking a day after the month view costs no
  provider round trip either. Its slots can therefore be up to the cache's
  lifetime old; the booking submit re-reads the calendars uncached
  (`Tymeslot.Bookings.CalendarCheck`), and that read is what refuses a slot
  taken in the meantime.

  Errors stay uncached, for the reason `get_or_compute_events/2` exists at
  all: a timed-out calendar must be retried on the next request, not pinned
  empty for the TTL. `Tymeslot.Availability.changed/1` drops this entry with
  the folded maps, so a calendar sync cannot leave the two disagreeing about
  how fresh they are.

  Every view of the offer reads that one entry: the day, the month, the week
  view, the calendar's bookable layer and the setup preview. They therefore
  agree with each other, and a visitor paging through them costs the host's
  provider no further round trip.

  A request reaching past the booking window (`window_until:`, a series'
  later sessions) is read fresh over the range itself, padded as the busy
  set is, since the window fetch stops short of it.

  Either way the events come back with the bookability rule applied
  (`Tymeslot.Availability.Bookability`): the host's "Treat as Busy" or
  "Treat as Free" on an all-day event wins over its calendar. The cached entry is stored with
  the rule already applied; an override and a calendar's settings both call
  `Tymeslot.Availability.changed/1`, which drops it.

  A read refused because the host's calendars could not all be read is
  counted for `Tymeslot.Integrations.HealthCheck.Alerting` as a guest offered
  nothing, unless the request is the organiser's own view of their offer
  (`organiser_view: true`), where nobody was turned away.
  """

  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Availability.Reach
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.HealthCheck.Alerting

  @doc """
  The host's events for a read of `first_date..last_date`: the cached
  booking-window entry, or, for a request reaching past the window, the range
  itself read fresh.
  """
  @spec for_window(map(), {Date.t(), Date.t()}) :: {:ok, list()} | {:error, any()}
  def for_window(%{window_until: %Date{}} = request, dates), do: beyond_window(request, dates)
  def for_window(request, {first_date, _last_date}), do: booking_window(request, first_date)

  @doc """
  The context map the calendar fetch reads. Its contract names this one key
  only, so the demo provider's extra keys stay out of it.
  """
  @spec context(map()) :: map()
  def context(%{profile: profile}), do: %{organizer_profile: profile}

  defp booking_window(%{profile: %{user_id: user_id}} = request, date) do
    AvailabilityCache.get_or_compute_events(
      AvailabilityCache.booking_window_events_key(user_id),
      fn ->
        with {:ok, events} <- fresh(request, date) do
          {:ok, Bookability.apply_to_window(events, user_id)}
        end
      end
    )
  end

  defp beyond_window(%{profile: %{user_id: user_id}} = request, {first_date, last_date} = dates) do
    padding = Reach.utc_padding_days()

    with {:ok, events} <-
           user_id
           |> CalendarEvents.get_events_for_range_fresh(
             Date.add(first_date, -padding),
             Date.add(last_date, 1 + padding)
           )
           |> track(request) do
      {:ok, Bookability.apply_to_dates(events, user_id, dates)}
    end
  end

  defp fresh(%{profile: %{user_id: user_id}} = request, date) do
    date
    |> CalendarEvents.get_calendar_events_from_context(user_id, context(request))
    |> track(request)
  end

  defp track(result, %{organiser_view: true}), do: result

  defp track(result, %{profile: %{user_id: user_id}}),
    do: Alerting.track_availability(result, user_id)
end
