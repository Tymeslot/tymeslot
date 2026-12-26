defmodule Tymeslot.Integrations.Calendar.ICalNormaliser do
  @moduledoc """
  Normalises parsed iCalendar events into canonical `CalendarEvent` structs.

  Shared by every provider whose events arrive as iCalendar rather than as a
  vendor API payload: CalDAV (via `Tymeslot.Integrations.Calendar.CalDAV.EventProcessor`)
  and subscribed ICS feeds (via `Tymeslot.Integrations.Calendar.Ics.Provider`).
  Both hand it the map shape `Tymeslot.Integrations.Calendar.ICalParser` emits,
  so the timing, recurrence, and field mapping rules live here once instead of
  once per provider. Recurrence expansion lives in
  `Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion`, whose moduledoc
  documents the `_recurring`, `_occ_start`/`_occ_end` and `_uid_suffix`
  markers this module reads when it builds each event.

  The provider atom is threaded through rather than inferred: it lands on each
  `CalendarEvent` and in the skip diagnostics, and it is the only thing that
  differs between callers.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.CalDAV.HostAddresses
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.EventColour
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Format
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Timing
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.FloatingTimes
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.OwnClock
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.InvalidEventReport
  alias Tymeslot.Integrations.Calendar.Recurrence.RuleGaps
  alias Tymeslot.Integrations.Calendar.Reminder
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Utils.DateTimeUtils.Duration
  alias Tymeslot.Utils.MapKeys

  @duration_defaulted "unreadable DURATION or an end before the start, kept with the default length"
  @later_dates_unchanged "change of a date and all later ones, shown on that date alone"

  @doc """
  Expands and normalises `raw_events` into `CalendarEvent` structs.

  Recurring events are expanded over the context's `:expansion_range`, by
  default the sync window every provider reads, so a cached occurrence never
  falls outside the range the sync answers for.

  An event that names no zone is placed on the clock of the context's
  `:owner_timezone` (`ICalNormaliser.FloatingTimes`), and read as UTC without
  one.

  Events that fail validation are skipped, logged, and recorded with
  `UnreadEvents`, so one malformed entry never costs a whole sync and the
  sync run raises one operator alert for all of them. So is a series whose
  repeat rule or listed dates are not followed in full (`Recurrence.RuleGaps`),
  which is shown on the dates that are, and one holding a change for a date and
  all later ones, which is shown on that date alone. So is an event in a time
  zone that neither the time zone database nor its own document explains, which
  is read as in UTC or, when the document gives it, at the zone's standard
  offset. An event whose DURATION
  could not be read, or whose end comes before its start, is kept with the
  parser's default length, and logged and recorded the same way.

  A batch whose series come to more occurrences than are read at once, or take
  too long to follow (`ICalNormaliser.Expansion`), is refused whole as `:response_too_large`.
  """
  @spec normalise_events([map()], map(), atom()) ::
          {:ok, [CalendarEvent.t()]} | {:error, :response_too_large}
  def normalise_events(raw_events, context, provider) do
    with {:ok, events, _skipped} <- normalise_with_skipped(raw_events, context, provider),
         do: {:ok, events}
  end

  @doc """
  As `normalise_events/3`, answering the raw events it skipped beside the
  ones it built, for a caller to which a skipped event must not look like one
  that is gone.
  """
  @spec normalise_with_skipped([map()], map(), atom()) ::
          {:ok, [CalendarEvent.t()], [map()]} | {:error, :response_too_large}
  def normalise_with_skipped(raw_events, context, provider) do
    {range_start, range_end} = Map.get_lazy(context, :expansion_range, &Sync.window/0)

    with {:ok, expanded} <-
           raw_events
           |> HostAddresses.mark_declined(Map.get(context, :host_addresses, []))
           |> FloatingTimes.anchor(Map.get(context, :owner_timezone))
           |> Expansion.expand_each(range_start, range_end) do
      record_partly_read(expanded, context, provider)
      record_zone_gaps(expanded, context, provider)
      build_calendar_events(expanded, context, provider)
    end
  end

  defp record_partly_read(expanded, context, provider) do
    now = Clock.utc_now()
    raw_events = Enum.map(expanded, &elem(&1, 0))
    gaps = for raw <- raw_events, reason = gap(raw, now), do: {raw, reason}

    for {raw, reason} <- gaps ++ changes_of_later_dates(raw_events, now) do
      Logger.warning("Calendar series shown on only some of its dates",
        provider: provider,
        reason: reason,
        event_uid: raw[:uid],
        calendar_integration_id: context.calendar_integration_id
      )

      UnreadEvents.partly_read(provider, context, raw, reason)
    end
  end

  defp gap(raw, now) do
    rrule = raw[:rrule] || raw[:recurrence_rule]
    start = own_start(raw)

    if start && not Expansion.override?(raw) do
      if(rrule not in [nil, ""], do: RuleGaps.reason(rrule, start, now)) ||
        RuleGaps.listed_reason(raw[:rdate_gap], [start | raw[:rdates] || []], now)
    end
  end

  # The changes written for a date and all later ones (`RANGE=THISANDFUTURE`,
  # RFC 5545 §3.2.13) of the series that are not over, one of a kind for each.
  # One whose series is not among the events is taken to be over once it is
  # itself: when its later dates are cannot be told.
  defp changes_of_later_dates(raw_events, now) do
    changes =
      raw_events
      |> Enum.filter(&(Expansion.override?(&1) and &1[:recurrence_id_range] == :this_and_future))
      |> Enum.uniq_by(&{&1[:uid], &1[:status], &1[:transparency]})

    series =
      if changes == [],
        do: %{},
        else: for(raw <- raw_events, Expansion.series?(raw), into: %{}, do: {raw[:uid], raw})

    for change <- changes, not ended?(Map.get(series, change[:uid], change), now) do
      {change, @later_dates_unchanged}
    end
  end

  # The events whose times were read at a guess, as their zone could not be, one
  # for each series.
  defp record_zone_gaps(expanded, context, provider) do
    now = Clock.utc_now()

    for {%{zone_gap: reason} = raw, _marks} when is_binary(reason) <-
          Enum.uniq_by(expanded, fn {raw, _marks} -> {raw[:uid], raw[:zone_gap]} end),
        not ended?(raw, now) do
      Logger.warning("Calendar event placed without its time zone",
        provider: provider,
        reason: reason,
        event_uid: raw[:uid],
        calendar_integration_id: context.calendar_integration_id
      )

      UnreadEvents.partly_read(provider, context, raw, reason)
    end
  end

  defp ended?(raw, now) do
    case own_start(raw) do
      nil ->
        false

      start ->
        RuleGaps.ended?(
          raw[:rrule] || raw[:recurrence_rule],
          [start | raw[:rdates] || []],
          now
        )
    end
  end

  # The start on the clock the event's rule is followed on.
  defp own_start(raw) do
    case OwnClock.of(raw) do
      nil -> event_start(raw)
      clock -> OwnClock.first(clock)
    end
  end

  defp event_start(raw),
    do: Expansion.in_event_zone(raw[:dtstart] || raw[:start_time], raw[:timezone])

  # What the occurrences of a series have in common is worked out once and
  # shared by them all: a series can come to hundreds, each otherwise holding a
  # copy of every guest and every exception.
  defp occurrences({_raw, []}, _context, _provider), do: []

  defp occurrences({raw, marks}, context, provider) do
    fields = event_fields(raw, context, provider)
    Stream.map(marks, &{Map.merge(raw, &1), fields})
  end

  defp build_calendar_events(expanded, context, provider) do
    {events, skipped, defaulted} =
      expanded
      |> Stream.flat_map(&occurrences(&1, context, provider))
      |> Enum.reduce({[], [], %{}}, fn {raw, fields}, {acc, skipped, defaulted} ->
        case build_calendar_event(raw, fields) do
          {:ok, event} ->
            {[event | acc], skipped, note_default(defaulted, raw)}

          {:error, reason} ->
            record_skip(raw, context, provider, reason)
            {acc, [raw | skipped], defaulted}
        end
      end)

    defaulted |> Map.values() |> Enum.each(&record_default(&1, context, provider))

    {:ok, Enum.reverse(events), Enum.reverse(skipped)}
  end

  # A VEVENT kept with a default duration is reported once, however many
  # occurrences it expands to, and only when it was kept: one skipped for
  # another reason is reported as skipped alone.
  defp note_default(defaulted, %{duration_defaulted: true} = raw),
    do: Map.put_new(defaulted, {raw[:uid], raw[:recurrence_id]}, raw)

  defp note_default(defaulted, _raw), do: defaulted

  defp record_skip(raw, context, provider, reason) do
    Logger.warning("Skipping invalid calendar event",
      provider: provider,
      reason: reason,
      event_uid: raw[:uid],
      calendar_integration_id: context.calendar_integration_id
    )

    UnreadEvents.skipped(provider, context, raw, reason)
  end

  defp record_default(raw, context, provider) do
    Logger.warning("Calendar event kept with a default duration",
      provider: provider,
      reason: @duration_defaulted,
      event_uid: raw[:uid],
      calendar_integration_id: context.calendar_integration_id
    )

    InvalidEventReport.record_default(provider, context, raw[:uid], @duration_defaulted)
  end

  @doc """
  The reminders the sync caches for the master event of a stored document,
  or `:error` when the document does not parse to exactly one master.

  The master is the one VEVENT without a `RECURRENCE-ID`: a recurring
  series' resource also holds a VEVENT per edited occurrence, and those carry
  alarms of their own. It is the VEVENT `ICalBuilder.Patcher` edits, so its
  alarms are the ones a patch would replace.
  """
  @spec document_reminders(String.t()) :: {:ok, [Reminder.t()]} | :error
  def document_reminders(document) when is_binary(document) do
    with {:ok, events} <- ICalParser.parse(document),
         [master] <- Enum.reject(events, &Expansion.override?/1) do
      {:ok, map_reminders(master[:valarm])}
    else
      _other -> :error
    end
  end

  @doc "See `Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion.expand_occurrences/3`."
  defdelegate expand_occurrences(raw_events, range_start, range_end), to: Expansion

  @doc "See `Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion.occurrence_key/2`."
  defdelegate occurrence_key(value, timezone), to: Expansion

  @doc "See `Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion.slot_key/3`."
  defdelegate slot_key(value, at, slots), to: Expansion

  # The canonical CalendarEvent schema stores recurrence_exceptions as
  # `{:array, :date}`, while EXDATE values from the iCal parser are DateTimes
  # (the recurrence expander needs them as DateTimes for occurrence comparison).
  # Convert at the storage boundary.
  defp exdates_as_dates(exdates) when is_list(exdates) do
    Enum.map(exdates, fn
      %DateTime{} = dt -> DateTime.to_date(dt)
      %Date{} = d -> d
    end)
  end

  defp exdates_as_dates(_other), do: []

  defp build_calendar_event(raw, fields) do
    {all_day, start_val, end_val, timezone} = resolve_timing(raw)

    fields
    |> Map.put(:uid, build_uid(raw))
    |> Map.put(:former_uids, former_uids(raw))
    |> Map.merge(timing_fields(all_day, start_val, end_val))
    |> maybe_put_timezone(timezone)
    |> CalendarEvent.new()
  end

  # Everything but the identity and the times of an occurrence.
  defp event_fields(raw, context, provider) do
    %{
      provider: provider,
      calendar_integration_id: context.calendar_integration_id,
      provider_calendar_id: calendar_id_for(raw, context),
      provider_event_id: raw[:href] || raw[:uid],
      synced_at: context.synced_at,
      summary: raw[:summary],
      description: raw[:description],
      location: raw[:location],
      visibility: map_visibility(raw[:class]),
      transparency: map_transparency(raw[:transparency]),
      status: map_status(raw[:status]),
      organiser: map_organiser(raw[:organizer]),
      attendees: attendees(raw),
      reminders: map_reminders(raw[:valarm]),
      recurrence_rule: raw[:rrule] || raw[:recurrence_rule],
      recurrence_exceptions: exdates_as_dates(raw[:exdate] || raw[:exdates] || []),
      recurrence_id: raw[:recurrence_id],
      recurrence_id_range: raw[:recurrence_id_range],
      etag: raw[:etag],
      colour: EventColour.nearest_key(raw[:colour]),
      provider_metadata: metadata(raw),
      raw_ical: raw[:raw_ical],
      created_by_tymeslot: tymeslot_origin?(raw)
    }
  end

  defp former_uids(raw) do
    for {suffix, held} <- raw[:_former_suffixes] || [],
        do: {"#{raw[:uid]}_#{suffix}", held}
  end

  # Stored as JSON, which a zone's definition is not. The keys of the dates a
  # series lists cannot be told without it, so they are kept instead.
  defp metadata(raw) do
    kept =
      Map.drop(
        raw,
        [:raw_ical, :href, :partly_read, :duration_defaulted, :rdate_gap, :zone_gap, :vtimezone] ++
          FloatingTimes.marker_keys()
      )

    case {raw[:rdates], OwnClock.of(raw)} do
      {[_date | _dates] = listed, %OwnClock{} = clock} ->
        Map.put(kept, :rdate_keys, Enum.map(listed, &OwnClock.listed_key(clock, &1)))

      _known_zone_or_none ->
        kept
    end
  end

  # A CalDAV batch can span several collections, but the sync builds one context
  # for the whole batch, so `context.provider_calendar_id` is only ever the
  # integration's first path. The event's href is rooted at the collection it
  # actually lives in, which makes it the authoritative signal; match it against
  # the paths the integration knows rather than parsing it, so a server whose
  # hrefs are shaped unexpectedly falls back instead of inventing a calendar.
  # Longest match wins: CalDAV collections can nest, and the deepest one is the
  # collection the event belongs to. ICS feeds carry no paths and keep the
  # context value, which is correct — a subscription is a single calendar.
  defp calendar_id_for(%{href: href}, context) when is_binary(href) do
    case matching_paths(href, context) do
      [] -> context.provider_calendar_id
      paths -> Enum.max_by(paths, &byte_size/1)
    end
  end

  defp calendar_id_for(_raw, context), do: context.provider_calendar_id

  defp matching_paths(href, context) do
    context
    |> Map.get(:calendar_paths, [])
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(href, &1)))
  end

  # --- Timing resolution ---

  defp resolve_timing(%{_recurring: true} = raw) do
    # Expanded occurrence — times come from RecurrenceExpander
    occ_start = raw[:_occ_start]
    occ_end = raw[:_occ_end]
    resolve_timing_values(occ_start, occ_end)
  end

  # The parser hands DTSTART over in UTC, so an event that is not expanded (a
  # one-off, or an occurrence override) is put back in its own zone first, as
  # `Expansion` does for a master: the zone its start carries is the one
  # the row records, and a row that recorded UTC for a Berlin event would have
  # its next edit written as a UTC wall clock under the Berlin TZID.
  defp resolve_timing(raw) do
    start_val = event_start(raw)
    end_val = raw[:dtend] || raw[:end_time]
    resolve_timing_values(start_val, end_val)
  end

  defp resolve_timing_values(start_val, end_val) do
    cond do
      is_struct(start_val, Date) ->
        # RFC 5545 §3.8.2.2: when DTEND is absent for a DATE-valued event,
        # it defaults to DTSTART + P1D (one day later). One not after the
        # start, which some producers write for a single day, is read the same.
        effective_end = Timing.exclusive_end(end_date(end_val) || start_val, start_val)
        {true, start_val, effective_end, nil}

      radicale_all_day?(start_val, end_val) ->
        {true, DateTime.to_date(start_val), DateTime.to_date(end_val), nil}

      is_struct(start_val, DateTime) ->
        tz = start_val.time_zone
        {false, DateTime.shift_zone!(start_val, "Etc/UTC"), end_datetime(end_val, tz), tz}

      true ->
        {false, start_val, end_val, nil}
    end
  end

  # RFC 5545 §3.8.2.2 requires DTSTART and DTEND to share a value type, but
  # producers do emit a `VALUE=DATE` DTSTART against a `DATE-TIME` DTEND (and the
  # reverse). The iCal parser types each property independently, so the mismatch
  # reaches here intact. DTSTART decides the representation and DTEND is
  # converted to match; otherwise the event carries a `%DateTime{}` in a `:date`
  # column (or the reverse) and is dropped by `CalendarEvent.validate_timing/1`.
  #
  # DTEND is exclusive in both representations, so the conversions preserve the
  # instant the event stops blocking: a DTEND carrying a time of day rounds up to
  # the following date rather than truncating away that final part-day.
  defp end_date(nil), do: nil
  defp end_date(%Date{} = date), do: date

  defp end_date(%DateTime{} = dt) do
    date = DateTime.to_date(dt)

    if Time.compare(DateTime.to_time(dt), ~T[00:00:00]) == :eq do
      date
    else
      Date.add(date, 1)
    end
  end

  defp end_datetime(%DateTime{} = dt, _timezone), do: DateTime.shift_zone!(dt, "Etc/UTC")

  # A DATE-valued DTEND carries no zone, so it means midnight local to the event
  # and is resolved in DTSTART's zone. Reading it as UTC instead would end the
  # event early anywhere east of Greenwich, freeing time the user is still busy.
  # A DST transition can leave that midnight ambiguous or missing; both take the
  # later instant, which keeps the longer of the two readings blocked.
  defp end_datetime(%Date{} = date, timezone) do
    case DateTime.new(date, ~T[00:00:00], timezone) do
      {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
      {:ambiguous, _first, second} -> DateTime.shift_zone!(second, "Etc/UTC")
      {:gap, _just_before, just_after} -> DateTime.shift_zone!(just_after, "Etc/UTC")
      {:error, _reason} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    end
  end

  defp end_datetime(other, _timezone), do: other

  # A moment at midnight (DTSTART with no end) is not a whole day.
  defp radicale_all_day?(same, same), do: false

  defp radicale_all_day?(
         %DateTime{hour: 0, minute: 0, second: 0, time_zone: "Etc/UTC"},
         %DateTime{hour: 0, minute: 0, second: 0, time_zone: "Etc/UTC"}
       ),
       do: true

  defp radicale_all_day?(_start, _end), do: false

  defp timing_fields(true, start_date, end_date) do
    %{all_day: true, start_date: start_date, end_date: end_date}
  end

  defp timing_fields(false, start_at, end_at) do
    %{all_day: false, start_at: start_at, end_at: end_at}
  end

  defp maybe_put_timezone(attrs, nil), do: attrs
  defp maybe_put_timezone(attrs, tz), do: Map.put(attrs, :timezone, tz)

  # --- UID generation ---

  defp build_uid(%{_uid_suffix: suffix} = raw) when is_binary(suffix),
    do: "#{raw[:uid]}_#{suffix}"

  defp build_uid(raw), do: raw[:uid]

  # --- Field mappers ---

  defp tymeslot_origin?(raw), do: Format.uid_origin(raw[:uid]) == :tymeslot

  defp map_visibility("PUBLIC"), do: :public
  defp map_visibility("PRIVATE"), do: :private
  defp map_visibility("CONFIDENTIAL"), do: :confidential
  defp map_visibility(_other), do: nil

  defp map_transparency("TRANSPARENT"), do: :transparent
  defp map_transparency("transparent"), do: :transparent
  defp map_transparency(_other), do: :opaque

  defp map_status("CONFIRMED"), do: :confirmed
  defp map_status("TENTATIVE"), do: :tentative
  defp map_status("CANCELLED"), do: :cancelled
  # Not an iCalendar STATUS value: set by `CalDAV.HostAddresses` on an event
  # the host declined.
  defp map_status("DECLINED"), do: :declined
  defp map_status(_other), do: :confirmed

  defp map_organiser(nil), do: nil

  defp map_organiser(organiser) when is_map(organiser) do
    %{
      email: MapKeys.get(organiser, :email),
      display_name: organiser["CN"] || organiser["name"] || organiser[:display_name]
    }
  end

  defp map_organiser(organiser) when is_binary(organiser) do
    email =
      case Regex.run(~r/mailto:(.+)/i, organiser) do
        [_match, addr] -> String.trim(addr)
        nil -> organiser
      end

    %{email: email, display_name: nil}
  end

  defp map_organiser(_other), do: nil

  # An event Tymeslot wrote on a server that would invite an `ATTENDEE`
  # itself carries its guests as `CONTACT` lines instead (`CalDAV.Scheduling`'s
  # `:contact` mode), and the event is no less theirs to be told about:
  # without them here, the sync left it guestless, and deleting or moving it
  # told nobody. Taken only from an event of Tymeslot's own (its UID) that
  # names no `ATTENDEE`, which is the block `Patcher` treats as Tymeslot's
  # too; a `CONTACT` on anyone else's event is not a guest. A `CONTACT` line
  # carries no reply, nor any way to record one, so such a guest has none to
  # show (`Attendee`'s `nil`) rather than one pending for ever.
  defp attendees(raw) do
    case map_attendees(raw[:attendee] || raw[:attendees]) do
      [] -> if tymeslot_origin?(raw), do: map_contacts(raw[:contacts]), else: []
      attendees -> attendees
    end
  end

  defp map_contacts(contacts) when is_list(contacts),
    do: Enum.map(contacts, &Attendee.new(email: &1["email"], display_name: &1["name"]))

  defp map_contacts(_other), do: []

  defp map_attendees(nil), do: []
  defp map_attendees(attendees) when is_list(attendees), do: Enum.map(attendees, &map_attendee/1)
  defp map_attendees(_other), do: []

  # `ICalParser` is the only producer: it has already read the `CN` and
  # `PARTSTAT` parameters off the `ATTENDEE` line into `"name"` and a
  # lower-cased `"status"`, so those are the only spellings that arrive.
  defp map_attendee(a) when is_map(a) do
    Attendee.new(
      email: a["email"],
      display_name: a["name"],
      response_status: reply(map_partstat(a["status"]), a["rsvp"])
    )
  end

  defp map_attendee(_other), do: Attendee.new([])

  # RFC 5545 §3.2.12: an absent PARTSTAT means NEEDS-ACTION, and DELEGATED is
  # not a reply any provider can carry.
  defp map_partstat("accepted"), do: :accepted
  defp map_partstat("declined"), do: :declined
  defp map_partstat("tentative"), do: :tentative
  defp map_partstat(_other), do: :needs_action

  # An attendee no reply was asked of (`RSVP=FALSE`, as Tymeslot writes the
  # guests of a plain calendar event, whose invitation offers no way to
  # answer) is not waiting to answer: until a reply does arrive there is none
  # to show (`Attendee`'s `nil`), rather than one pending for ever.
  defp reply(:needs_action, false), do: nil
  defp reply(status, _rsvp), do: status

  @doc """
  The reminder the sync reads from one VALARM, given as its unfolded content
  lines, or `nil` for an alarm a reminder cannot express.

  `ICalBuilder.Patcher` matches a document's alarms to an edit's reminders
  with it, so an alarm is recognised by exactly the reading the sync cached
  for it, approximations included.
  """
  @spec alarm_reminder([String.t()]) :: Reminder.t() | nil
  def alarm_reminder(lines) when is_list(lines),
    do: lines |> ICalParser.parse_alarm() |> map_alarm() |> List.first()

  # A reminder is a lead time before the start, so only an alarm whose
  # TRIGGER is a duration relative to the start, at or before it, maps to
  # one. An alarm at a fixed time, relative to the end, or after the start is
  # left out of the cache; the server's copy keeps it, because a write keeps
  # every alarm a reminder cannot express.
  defp map_reminders(alarms) when is_list(alarms), do: Enum.flat_map(alarms, &map_alarm/1)
  defp map_reminders(_other), do: []

  defp map_alarm(%{trigger: trigger, trigger_related: "START", trigger_value: "DURATION"} = alarm)
       when is_binary(trigger) do
    case Duration.parse_signed(trigger) do
      {:ok, seconds} when seconds <= 0 ->
        [%{method: alarm_method(alarm[:action]), minutes_before: div(-seconds, 60)}]

      _after_start_or_unreadable ->
        []
    end
  end

  defp map_alarm(_other), do: []

  defp alarm_method(action) when is_binary(action) do
    if String.upcase(action) == "EMAIL", do: :email, else: :popup
  end

  defp alarm_method(_no_action), do: :popup
end
