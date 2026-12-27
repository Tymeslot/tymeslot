defmodule Tymeslot.Agenda do
  @moduledoc """
  Builds the dashboard agenda: a merged, deduplicated view of the user's
  upcoming Tymeslot bookings and synced external calendar events.

  The result (`Agenda.Day`) surfaces the next appointment as a hero and groups
  the rest into Today and Tomorrow, all in the user's timezone. This is a
  cross-domain read that orchestrates the `Meetings` and calendar contexts — it
  owns no storage of its own.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Agenda.Day
  alias Tymeslot.Agenda.Entry
  alias Tymeslot.CalendarGrid
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Utils.DateTimeUtils

  # How far ahead to look for the hero when nothing is scheduled today/tomorrow.
  @lookahead_days 31
  @default_timezone "Etc/UTC"
  # Upper bound on confirmed bookings pulled in — far more than a two-day agenda
  # plus a hero fallback ever needs.
  @meeting_limit 100
  # Upper bound on cached external calendar events pulled in for the lookahead
  # window — far more than a two-day agenda plus a hero fallback ever needs,
  # but wide enough to absorb a busy calendar's recurring-event instances.
  @external_event_limit 300

  @doc """
  Assembles the Today/Tomorrow agenda for `user` in `timezone`.

  `user` needs `:id`, which resolves both the calendar integrations and the
  bookings they organise. A nil/blank/unknown timezone falls back to UTC.
  """
  @spec day_agenda(map(), String.t() | nil) :: Day.t()
  def day_agenda(user, timezone) do
    now = DateTime.utc_now()
    tz = normalize_timezone(timezone)
    today = to_local_date(now, tz)
    tomorrow = Date.add(today, 1)
    window_end = DateTime.add(now, @lookahead_days * 86_400, :second)

    integrations = active_integrations(user)
    overrides = load_overrides(user)

    entries =
      user
      |> gather_entries(integrations, overrides, now, window_end, tz)
      |> Enum.filter(&upcoming?(&1, now))
      |> Enum.sort_by(& &1.start_at, DateTime)

    {next, rest} = pop_hero(entries)

    %Day{
      next: next,
      today: Enum.filter(rest, &Entry.covers?(&1, today, tz)),
      tomorrow: Enum.filter(rest, &Entry.covers?(&1, tomorrow, tz)),
      has_calendar?: integrations != [],
      later?: next != nil and Date.after?(next.day, tomorrow),
      timezone: tz
    }
  end

  # --- Gathering & merging ---------------------------------------------------

  defp gather_entries(user, integrations, overrides, now, window_end, tz) do
    # The `/2` query filters to live confirmed bookings, excluding slots
    # voided by a pending reschedule request; `/1` would include pending
    # and cancelled ones, which have no place on the agenda.
    meetings = Meetings.list_upcoming_meetings_for_organizer(user.id, @meeting_limit)

    calendar_names = Map.new(integrations, &{&1.id, &1.name})

    events =
      integrations
      |> Enum.map(& &1.id)
      |> CalendarGrid.list_events_for_range(now, window_end, limit: @external_event_limit)
      |> Calendar.visible_events(integrations)

    booked_identifiers = booked_identifiers(user, events)
    external = Enum.reject(events, &drop_external?(&1, booked_identifiers))

    Enum.map(meetings, &entry_from_meeting(&1, tz, overrides)) ++
      Enum.map(external, &entry_from_event(&1, tz, calendar_names, overrides))
  end

  # Bookings synced to the calendar reappear as provider events; dedup on the
  # shared identifier so the (richer) Tymeslot copy is the one we keep. Matched
  # against every booking the user organises, not only the confirmed ones
  # listed above: a booking held back by a pending reschedule request, or past
  # the listing's limit, still has its event in the calendar and is not an
  # external appointment. `created_by_tymeslot` cannot stand in for this: it is
  # also set on events the organiser drew on the grid, on another instance's
  # bookings, and on events an older release wrongly claimed, and all of those
  # are the organiser's real appointments.
  defp booked_identifiers(user, events) do
    identifiers =
      events
      |> ExternalCalendar.calendar_identifier_set()
      |> MapSet.to_list()

    ExternalCalendar.organizer_calendar_identifiers(user.id, identifiers)
  end

  # An external event is dropped when it is one of our own synced bookings, a
  # cancellation, an invitation the host declined, a free/transparent block, or
  # a timed event missing its start.
  defp drop_external?(event, booked_identifiers) do
    event.status in ["cancelled", "declined"] or
      event.transparency == "transparent" or
      (not event.all_day and is_nil(event.start_at)) or
      ExternalCalendar.linked_to_calendar_event?(event, booked_identifiers)
  end

  # The hero is the next *timed* entry; all-day entries stay in their day group.
  defp pop_hero(entries) do
    case Enum.find(entries, &(not &1.all_day?)) do
      nil -> {nil, entries}
      hero -> {hero, List.delete(entries, hero)}
    end
  end

  defp upcoming?(%Entry{end_at: end_at}, now), do: DateTime.compare(end_at, now) == :gt

  # --- Normalisation ---------------------------------------------------------

  defp entry_from_meeting(meeting, tz, overrides) do
    target = {:meeting, meeting.id}

    %Entry{
      id: "meeting-" <> to_string(meeting.id),
      source: :tymeslot,
      title: presence(meeting.title),
      day: to_local_date(meeting.start_time, tz),
      start_at: meeting.start_time,
      end_at: meeting.end_time,
      all_day?: false,
      # A default location label ("In person") reads in the dashboard's language.
      location: presence(MeetingTypes.display_location(meeting.location, meeting.location_kind)),
      join_url: Meetings.organizer_join_url(meeting),
      who: who(meeting),
      who_email: who_email(meeting),
      calendar: nil,
      colour: Calendar.resolve_event_colour(overrides, target, nil),
      target: target
    }
  end

  defp entry_from_event(%{all_day: true} = event, tz, calendar_names, overrides) do
    end_date = event.end_date || Date.add(event.start_date, 1)
    target = event_target(event)

    %Entry{
      id: "event-" <> to_string(event.id),
      source: :external,
      title: presence(event.summary),
      day: event.start_date,
      start_at: local_midnight(event.start_date, tz),
      end_at: local_midnight(end_date, tz),
      all_day?: true,
      location: presence(event.location),
      join_url: nil,
      who: organiser_name(event.organiser),
      calendar: calendar_name(event, calendar_names),
      colour: Calendar.resolve_event_colour(overrides, target, event.colour),
      target: target
    }
  end

  defp entry_from_event(event, tz, calendar_names, overrides) do
    end_at = event.end_at || DateTime.add(event.start_at, 3600, :second)
    target = event_target(event)

    %Entry{
      id: "event-" <> to_string(event.id),
      source: :external,
      title: presence(event.summary),
      day: to_local_date(event.start_at, tz),
      start_at: event.start_at,
      end_at: end_at,
      all_day?: false,
      location: presence(event.location),
      join_url: presence(event.video_link),
      who: organiser_name(event.organiser),
      calendar: calendar_name(event, calendar_names),
      colour: Calendar.resolve_event_colour(overrides, target, event.colour),
      target: target
    }
  end

  # Who a booking is with. A group meeting has no attendee: one live
  # participant is named, with a "+3" for the guests they bring, and several
  # are counted with their guests (the list query loads only the live ones,
  # `Seats.seats_taken/2` says who counts). A meeting the host manages
  # (`HostManaged.managed?/1`) names no one, as on the calendar grid: its
  # attendee is only the first of its guests, so naming them would read as if
  # they had booked it.
  defp who(meeting) do
    cond do
      HostManaged.managed?(meeting) -> nil
      Meetings.group?(meeting) -> participants_label(meeting)
      true -> presence(meeting.attendee_name)
    end
  end

  # The address beside `who`: a group meeting has one only while a single
  # participant is named, since a count of several has no one address.
  defp who_email(meeting) do
    cond do
      HostManaged.managed?(meeting) -> nil
      Meetings.group?(meeting) -> participants_email(meeting.participants)
      true -> presence(meeting.attendee_email)
    end
  end

  defp participants_email([participant]), do: presence(participant.email)
  defp participants_email(_participants), do: nil

  defp participants_label(%{participants: []}), do: nil

  defp participants_label(%{participants: participants, guests: guests}) do
    case {participants, Seats.seats_taken(participants, guests)} do
      {[participant], 1} ->
        presence(participant.name)

      {[participant], people} ->
        "#{participant.name} +#{people - 1}"

      {_several, people} ->
        dngettext("dashboard_home", "%{count} participant", "%{count} participants", people)
    end
  end

  defp event_target(event), do: {:external, event.calendar_integration_id, event.uid}

  # --- Helpers ---------------------------------------------------------------

  defp active_integrations(%{id: id}) when is_integer(id) do
    id
    |> Calendar.list_integrations()
    |> Enum.filter(& &1.is_active)
  end

  defp active_integrations(_user), do: []

  defp load_overrides(%{id: id}) when is_integer(id), do: Calendar.overrides_for(id)
  defp load_overrides(_user), do: %{}

  defp calendar_name(%{calendar_integration_id: id}, calendar_names),
    do: presence(Map.get(calendar_names, id))

  defp to_local_date(datetime, tz) do
    datetime
    |> DateTimeUtils.convert_to_timezone(tz)
    |> DateTime.to_date()
  end

  # Total by construction: midnight can be a DST gap or ambiguous in some zones,
  # and an all-day chip must never crash the dashboard.
  defp local_midnight(date, tz), do: DateTimeUtils.create_datetime_safe(date, ~T[00:00:00], tz)

  defp organiser_name(organiser) when is_map(organiser) do
    presence(organiser["displayName"]) || presence(organiser["name"]) ||
      presence(organiser["email"]) || presence(organiser[:displayName]) ||
      presence(organiser[:name]) || presence(organiser[:email])
  end

  defp organiser_name(_organiser), do: nil

  defp normalize_timezone(tz) when is_binary(tz) and tz != "" do
    case DateTime.now(tz) do
      {:ok, _dt} -> tz
      _error -> @default_timezone
    end
  end

  defp normalize_timezone(_tz), do: @default_timezone

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_value), do: nil
end
