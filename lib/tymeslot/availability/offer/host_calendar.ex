defmodule Tymeslot.Availability.Offer.HostCalendar do
  @moduledoc """
  How `Tymeslot.Availability.Offer` reads the host's calendar events.

  The provider fetch behind this is window-shaped, not month-shaped: whatever
  dates are asked about, it reads the host's whole booking window. That runs
  from `Reach.utc_padding_days/0` before today in UTC, because from 00:00 UTC
  a host behind UTC is still on the previous date, whose all-day events and
  late events' buffers still close times on it. It ends `Reach.meeting_days/0`
  past the last date the longest of the host's windows opens, over every
  schedule and meeting type, since one read serves them all. Folding it under
  a key built from the 42-day *display* range would therefore store the same
  event list once per rendered month and guarantee a miss for anything that
  moves the calendar, worst of all the next-available forward search, which
  re-enters `days_in_range/4` once per hop and would otherwise buy an
  identical round trip to the host's calendar each time, on exactly the fully
  booked hosts the search exists to help.

  So the events get their own entry (`booking_window/1`), keyed on the user
  alone because nothing else in the request shapes the fetch. The folded map
  keeps its display-range key: the fold is what actually differs between
  hops. A date click reads the same entry, so picking a day after the month
  view costs no provider round trip either. Its slots can therefore be up to
  the cache's lifetime old; the booking submit re-reads the calendars
  uncached (`Tymeslot.Bookings.CalendarCheck`), and that read is what refuses
  a slot taken in the meantime.

  Errors stay uncached, for the reason `get_or_compute_events/2` exists at
  all: a timed-out calendar must be retried on the next request, not pinned
  empty for the TTL. `Tymeslot.Availability.changed/1` drops this entry with
  the folded maps, so a calendar sync cannot leave the two disagreeing about
  how fresh they are.

  Every view of the offer reads that one entry: the day, the month, the week
  view, the calendar's bookable layer and the setup preview. They therefore
  agree with each other, and a visitor paging through them costs the host's
  provider no further round trip.

  A visitor waits 8 seconds for that read (`:visitor_calendar_wait_ms`).
  A calendar server that needs longer gets `{:error, :calendar_slow}`, which
  the page shows with a button to try again, while the read goes on in a task
  of its own and fills the entry; whoever asks meanwhile waits for the same
  read. The organiser's own view waits for as long as the read takes.

  A request reaching past the booking window (`window_until:`, a series'
  later sessions) is read fresh over the range itself, padded as the busy
  set is, since the window fetch stops short of it. It has no such limit:
  nothing keeps its answer, so a later try would start over.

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

  alias Tymeslot.AppEnv
  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Availability.Cache
  alias Tymeslot.Availability.Reach
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.HealthCheck.Alerting
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Validation.Constraints

  @visitor_wait_ms :timer.seconds(8)

  # A host with no schedule of their own is offered the default window.
  @default_window_days Constraints.scheduling_policy_defaults().advance_booking_days

  @doc """
  The host's events for a read of `first_date..last_date`: the cached
  booking-window entry, or, for a request reaching past the window, the range
  itself read fresh.
  """
  @spec for_window(map(), {Date.t(), Date.t()}) :: {:ok, list()} | {:error, any()}
  def for_window(%{window_until: %Date{}} = request, dates), do: beyond_window(request, dates)
  def for_window(request, _dates), do: booking_window(request)

  @doc """
  The context map the calendar fetch reads. Its contract names this one key
  only, so the demo provider's extra keys stay out of it.
  """
  @spec context(map()) :: map()
  def context(%{profile: profile}), do: %{organizer_profile: profile}

  defp booking_window(%{organiser_view: true} = request), do: cached_window(request)

  defp booking_window(request) do
    task = Tasks.async_nolink(Tymeslot.TaskSupervisor, fn -> cached_window(request) end)
    wait_ms = AppEnv.get_env(:tymeslot, :visitor_calendar_wait_ms, @visitor_wait_ms)

    # `ignore/1` leaves the read running, and returns its answer if that
    # arrived just as the wait ended.
    case Task.yield(task, wait_ms) || Task.ignore(task) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, reason}
      nil -> {:error, :calendar_slow}
    end
  end

  defp cached_window(%{profile: %{user_id: user_id}} = request) do
    Cache.get_or_compute_events(
      Cache.booking_window_events_key(user_id),
      fn ->
        with {:ok, events} <- fresh(request) do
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

  defp fresh(%{profile: %{user_id: user_id} = profile} = request) do
    today = Clock.utc_today()

    user_id
    |> CalendarEvents.get_events_for_range_fresh(
      Date.add(today, -Reach.utc_padding_days()),
      Date.add(today, window_days(profile) + Reach.meeting_days())
    )
    |> track(request)
  end

  defp window_days(%{id: profile_id, user_id: user_id}) when is_integer(profile_id) do
    profile_id
    |> Schedules.list_for_profile()
    |> Enum.map(& &1.advance_booking_days)
    |> Enum.concat(List.wrap(MeetingTypes.max_advance_booking_days_override(user_id)))
    |> Enum.max(fn -> @default_window_days end)
  end

  defp window_days(_profile), do: @default_window_days

  defp track(result, %{organiser_view: true}), do: result

  defp track(result, %{profile: %{user_id: user_id}}),
    do: Alerting.track_availability(result, user_id)
end
