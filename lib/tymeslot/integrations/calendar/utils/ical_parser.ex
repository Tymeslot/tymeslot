defmodule Tymeslot.Integrations.Calendar.ICalParser do
  @moduledoc """
  Robust iCal/vCalendar parser that handles various edge cases and formats.
  Replaces the problematic 'magical' library with a custom implementation.
  """

  require Logger
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Metrics
  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder
  alias Tymeslot.Integrations.Calendar.LargeReads
  alias Tymeslot.Integrations.Calendar.VTimezone
  alias Tymeslot.Timezones
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.DateTimeUtils.Duration
  alias Tymeslot.Utils.DateTimeUtils.ICal

  # Google's exports average about 20 bytes a line, the shortest of the real
  # calendars, so the largest document accepted anywhere, a 10 MB feed, stays
  # below this.
  @max_document_lines 600_000

  # The dates all EXDATE and RDATE lines of a document may list between them.
  # One line can hold millions, each parsed into a date of its own, so the
  # line limit does not bound them.
  @max_listed_dates 100_000

  # What stands in lower case, in whole or in part, where RFC 5545 §2 ignores
  # case: the name of a component after its BEGIN or END, and that of a
  # property. Extension properties are left as they are: a calendar may be full
  # of them, and none says when an event takes place.
  @lower_case_name ~r/^(?:(?i:begin|end):(?=[A-Z0-9-]*+[a-z])[A-Za-z0-9-]++|(?!X-|x-)[A-Z0-9-]*+[a-z][A-Za-z0-9-]*+(?=[;:]))/m

  # The lines an event stands between. Whole lines: a description may well hold
  # the same words, when somebody pastes an invitation into one.
  @event_begin ~r/^BEGIN:VEVENT[ \t]*$/m
  @event_end ~r/^END:VEVENT[ \t]*$/m

  @doc """
  Parses iCal content and returns a list of events.

  Returns {:ok, events} or {:error, reason}. The reason is `:too_large` for
  content whose EXDATE and RDATE lines list more than #{@max_listed_dates}
  dates between them.
  """
  @spec parse(binary()) :: {:ok, list(map())} | {:error, :too_large | String.t()}
  def parse(ical_content) when is_binary(ical_content) do
    with {:ok, events, _skipped} <- parse_with_skipped(ical_content), do: {:ok, events}
  end

  @doc """
  As `parse/1`, with the VEVENTs it leaves out: those without a UID or a start
  that can be read (`skip_reason/1`). Each comes as the events do, with `nil`
  for what could not be read. For a caller to which such an event must not look
  like one that is gone, or that tells someone about it.
  """
  @spec parse_with_skipped(binary()) ::
          {:ok, list(map()), list(map())} | {:error, :too_large | String.t()}
  def parse_with_skipped(ical_content) when is_binary(ical_content) do
    start_time = System.monotonic_time()
    size = byte_size(ical_content)

    # Normalize line endings and trim
    content = normalize_content(ical_content)

    result =
      if valid_ical_format?(content) do
        extract_events(content)
      else
        {:error, "Invalid iCal format"}
      end

    # Track parsing performance
    duration = System.monotonic_time() - start_time
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)

    event_count =
      case result do
        {:ok, events, _skipped} -> length(events)
        {:error, _reason} -> 0
      end

    Metrics.track_parsing_performance(:ical, size, duration_ms, event_count)

    result
  rescue
    error ->
      Logger.error("Failed to parse iCal content", error: LogFormat.reason(error))
      {:error, "Parse error: #{inspect(error)}"}
  end

  @doc "Why `parse_with_skipped/1` skipped `event`."
  @spec skip_reason(map()) :: String.t()
  def skip_reason(%{start_time: nil}), do: "missing or unreadable start"
  def skip_reason(%{uid: nil}), do: "missing UID"

  @doc """
  As `parse_with_skipped/1`, for a whole document from outside: an uploaded file or a
  published feed, which may be megabytes long and crafted to be costly.

  Parsing holds the document as lines, and as events and dates made from
  them, at many times its own size. So a document of more than
  #{@max_document_lines} lines is refused unread as `:too_large`, and
  a large one waits its turn, and is `:busy` when that does not come
  (`Tymeslot.Integrations.Calendar.LargeReads`).
  """
  @spec parse_document(binary()) ::
          {:ok, list(map()), list(map())} | {:error, :too_large | :busy | String.t()}
  def parse_document(content) when is_binary(content) do
    if count_lines(content, 1) > @max_document_lines,
      do: {:error, :too_large},
      else: LargeReads.run(content, fn -> parse_with_skipped(content) end)
  end

  # Private functions

  # Counts the line endings `LineFolder.unfold_lines/1` splits at.
  defp count_lines(<<"\r\n", rest::binary>>, count), do: count_lines(rest, count + 1)

  defp count_lines(<<char, rest::binary>>, count) when char in [?\r, ?\n],
    do: count_lines(rest, count + 1)

  defp count_lines(<<_char, rest::binary>>, count), do: count_lines(rest, count)
  defp count_lines(<<>>, count), do: count

  defp normalize_content(content) do
    content
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.trim()
    |> upcase_names()
  end

  # Done once for the document, so that everything reading it can look for a
  # name in upper case.
  defp upcase_names(content), do: Regex.replace(@lower_case_name, content, &String.upcase/1)

  defp valid_ical_format?(content) do
    String.contains?(content, "BEGIN:VCALENDAR") &&
      String.contains?(content, "END:VCALENDAR")
  end

  defp extract_events(content) do
    # The custom zones bundled in the payload (RFC 5545 §3.6.5), read once for
    # the whole of it. Those of the time zone database are not among them, which
    # has their full history.
    vtimezones = VTimezone.parse(content)

    blocks = extract_vevent_blocks(content)

    with {:ok, events, skipped} <-
           parse_event_blocks(blocks, vtimezones, @max_listed_dates, {[], []}) do
      zone = calendar_timezone(content)
      {:ok, put_calendar_timezone(events, zone), put_calendar_timezone(skipped, zone)}
    end
  end

  # The zone the document states for the whole calendar. Not a property of RFC
  # 5545, but what most publishers write, among the calendar's own properties
  # ahead of its components.
  defp calendar_timezone(content) do
    [properties | _events] = String.split(content, @event_begin, parts: 2)

    with [_line, name] <- Regex.run(~r/^X-WR-TIMEZONE(?:;[^:\n]*)?:(.+)$/mi, properties),
         zone when is_binary(zone) <- Timezones.sanitize(name),
         true <- Timezones.valid?(zone) do
      zone
    else
      _none -> nil
    end
  end

  # Carried by the events it can say anything about: those that name no zone
  # of their own.
  defp put_calendar_timezone(events, nil), do: events

  defp put_calendar_timezone(events, zone) do
    Enum.map(events, fn event ->
      if event.floating, do: Map.put(event, :calendar_timezone, zone), else: event
    end)
  end

  # `dates_left` is what remains of `@max_listed_dates`. Going over it refuses
  # the whole content: with some of its exclusions dropped, a series would show
  # occurrences that were cancelled.
  defp parse_event_blocks([], _vtimezones, _dates_left, {events, skipped}),
    do: {:ok, Enum.reverse(events), Enum.reverse(skipped)}

  defp parse_event_blocks([block | rest], vtimezones, dates_left, {events, skipped}) do
    {lines, subcomponents} = block |> LineFolder.unfold_lines() |> split_subcomponents()
    dates_left = dates_left - count_listed_dates(lines)

    if dates_left < 0 do
      {:error, :too_large}
    else
      event = parse_event(lines, subcomponents, vtimezones)

      read =
        if event.uid && event.start_time,
          do: {[event | events], skipped},
          else: {events, [event | skipped]}

      parse_event_blocks(rest, vtimezones, dates_left, read)
    end
  end

  defp count_listed_dates(lines) do
    lines
    |> Enum.filter(&(property_line?(&1, "EXDATE") or property_line?(&1, "RDATE")))
    |> Enum.sum_by(fn line -> for <<char <- line>>, char == ?,, reduce: 1, do: (n -> n + 1) end)
  end

  defp extract_vevent_blocks(content) do
    content
    |> String.split(@event_begin)
    |> Enum.drop(1)
    |> Enum.map(fn block ->
      case String.split(block, @event_end, parts: 2) do
        [event_content | _rest] -> "BEGIN:VEVENT\n" <> event_content <> "\nEND:VEVENT"
        [] -> nil
      end
    end)
    |> Enum.filter(&(&1 != nil))
  end

  defp parse_event(lines, subcomponents, vtimezones) do
    # Extract properties
    uid = extract_uid(lines)
    recurrence_rule = extract_property(lines, "RRULE")
    recurrence_id = extract_recurrence_id(lines)

    # Parse dates with timezone support
    dtstart = extract_datetime_property(lines, "DTSTART")
    dtend = lines |> extract_datetime_property("DTEND") |> in_zone_of(dtstart)
    start_time = parse_datetime_property(dtstart, vtimezones)

    list_dates = &extract_date_list(lines, &1, dtstart, is_struct(start_time, Date), vtimezones)
    exdates = list_dates.("EXDATE")
    # Occurrences added beside the rule's (RFC 5545 §3.8.5.2).
    rdates = list_dates.("RDATE")

    {{end_time, duration_defaulted}, nominal_length} =
      case parse_datetime_property(dtend, vtimezones) do
        nil ->
          duration = extract_property(lines, "DURATION")

          {calculate_end_time(start_time, duration, dtstart, vtimezones),
           nominal_length(start_time, duration)}

        dtend_time ->
          {{dtend_time, false}, nil}
      end

    lines
    |> descriptive_properties()
    |> Map.merge(%{
      uid: uid,
      recurrence_rule: recurrence_rule,
      recurrence_id: recurrence_id,
      recurrence_id_range: extract_recurrence_id_range(lines),
      # A RECURRENCE-ID carrying its own TZID, as an instant in UTC. `nil` for
      # the UTC, floating and DATE forms, which `recurrence_id` above already
      # says all there is to say about.
      recurrence_id_at: zoned_recurrence_id(lines, vtimezones),
      exdates: dates(exdates),
      rdates: dates(rdates),
      start_time: start_time,
      end_time: end_time,
      # A DURATION with whole days, which each occurrence of a series counts on
      # the clock for itself; `nil` for a length that is the same everywhere.
      nominal_length: nominal_length,
      # A DURATION that could not be read or an end before the start, so
      # `end_time` is the default length instead: an hour for a timed event,
      # a day for an all-day one. The normaliser reports it, as it reports
      # the events it skips.
      duration_defaulted: duration_defaulted,
      # The DTSTART TZID as written on the wire, already sanitised to an IANA
      # name. `start_time`/`end_time` above are converted to UTC, which throws
      # the zone away. Recurring events need it back to expand occurrences in
      # local wall-clock time across a DST transition (see
      # `Tymeslot.Integrations.Calendar.ICalNormaliser.expand_occurrences/3`).
      # `nil` for UTC, floating, and DATE-valued events, none of which have a
      # zone to restore.
      timezone: dtstart_timezone(dtstart),
      # That zone's definition, when only this file knows it: the zone database
      # cannot restore it, so `ICalNormaliser.OwnClock` expands the series by it.
      vtimezone: own_zone(start_time, dtstart, vtimezones),
      zone_gap: zone_gap([dtstart, dtend], vtimezones),
      # A DTSTART with neither a TZID nor a `Z` is a floating wall-clock time,
      # which `start_time`/`end_time` above read as UTC.
      # `ICalNormaliser.FloatingTimes` places it on the clock it belongs to.
      floating: floating?(dtstart),
      # An end counted from the start floats with it.
      floating_end: is_nil(dtend) or floating?(dtend),
      # The dates among a floating event's `exdates` and `rdates` that name
      # their own instant, and so do not float with it.
      fixed_dates: if(floating?(dtstart), do: fixed_dates(exdates ++ rdates), else: []),
      # The event's VALARMs, as written: each alarm's ACTION and TRIGGER,
      # which the normaliser maps to the reminders it can represent.
      valarm: extract_alarms(subcomponents)
    })
    |> settle_placed_end()
    |> put_rdate_gap(rdates)
  end

  # An empty UID names no event, just as a missing one does.
  defp extract_uid(lines) do
    case extract_property(lines, "UID") do
      "" -> nil
      uid -> uid
    end
  end

  # What the event says about itself, beside its identity and timing.
  defp descriptive_properties(lines) do
    %{
      summary: extract_property(lines, "SUMMARY"),
      description: extract_property(lines, "DESCRIPTION"),
      location: extract_property(lines, "LOCATION"),
      organizer: extract_organizer(lines),
      attendees: extract_attendees(lines),
      contacts: extract_contacts(lines),
      transparency: normalize_transp(enumerated_property(lines, "TRANSP")),
      status: enumerated_property(lines, "STATUS"),
      class: enumerated_property(lines, "CLASS"),
      colour:
        extract_property(lines, "COLOR") || extract_property(lines, "X-APPLE-CALENDAR-COLOR")
    }
  end

  # A VEVENT's subcomponents (its VALARMs, and RFC 9073's PARTICIPANT or
  # VLOCATION) reuse the event's property names: RFC 5545 §3.6.6 requires a
  # DESCRIPTION on a DISPLAY alarm. They are lifted out by nesting depth
  # before any property is matched, so that a property found in what remains
  # is the event's own, whether it comes before or after the alarm.
  defp split_subcomponents([event_begin | rest]),
    do: split_subcomponents(rest, [event_begin], [])

  defp split_subcomponents([], properties, components),
    do: {Enum.reverse(properties), Enum.reverse(components)}

  defp split_subcomponents([line | rest] = lines, properties, components) do
    if component_boundary?(line, "BEGIN:") do
      {component, remaining} = take_component(lines, 0, [])
      split_subcomponents(remaining, properties, [component | components])
    else
      split_subcomponents(rest, [line | properties], components)
    end
  end

  # Takes one component, nested ones included, up to its matching END. An
  # unterminated component runs to the end of the event block.
  defp take_component([], _depth, acc), do: {Enum.reverse(acc), []}

  defp take_component([line | rest], depth, acc) do
    depth =
      cond do
        component_boundary?(line, "BEGIN:") -> depth + 1
        component_boundary?(line, "END:") -> depth - 1
        true -> depth
      end

    if depth == 0,
      do: {Enum.reverse([line | acc]), rest},
      else: take_component(rest, depth, [line | acc])
  end

  # Upcases no more than the marker's length: a line can be megabytes long,
  # and upcasing one takes many times its size.
  defp component_boundary?(line, marker),
    do: line |> binary_slice(0, byte_size(marker)) |> String.upcase() == marker

  defp extract_alarms(components) do
    for [first | _rest] = lines <- components, String.upcase(first) == "BEGIN:VALARM" do
      read_alarm(lines)
    end
  end

  @doc """
  Reads one VALARM, given as its unfolded content lines, into the map
  `parse/1` lists under an event's `:valarm`: its `ACTION` and its `TRIGGER`
  with the trigger's `RELATED` and `VALUE` parameters.
  """
  @spec parse_alarm([String.t()]) :: map()
  def parse_alarm(lines) when is_list(lines),
    do: lines |> Enum.map(&upcase_names/1) |> read_alarm()

  defp read_alarm(lines) do
    trigger = extract_datetime_property(lines, "TRIGGER")

    %{
      action: extract_property(lines, "ACTION"),
      trigger: trigger && trigger.value,
      trigger_related: trigger_param(lines, "RELATED", "START"),
      trigger_value: trigger_param(lines, "VALUE", "DURATION")
    }
  end

  # RFC 5545 §3.8.6.3: TRIGGER is relative to the start unless RELATED=END,
  # and a duration unless VALUE=DATE-TIME.
  defp trigger_param(lines, param, default) do
    with line when is_binary(line) <- Enum.find(lines, &property_line?(&1, "TRIGGER")),
         {name_and_params, _value} = ContentLines.split_value(line),
         value when is_binary(value) <- ContentLines.parameter(name_and_params, param) do
      String.upcase(value)
    else
      _absent -> default
    end
  end

  defp property_line?(line, property_name),
    do:
      String.starts_with?(line, property_name <> ":") or
        String.starts_with?(line, property_name <> ";")

  defp dtstart_timezone(%{timezone: timezone}) when is_binary(timezone), do: timezone
  defp dtstart_timezone(_dtstart), do: nil

  defp floating?(%{value: value, timezone: nil}),
    do: Regex.match?(~r/T\d{6}$/, String.trim(value))

  defp floating?(_dtstart), do: false

  # RFC 5545 has the end and the listed dates of an event take the form of its
  # DTSTART, but some producers write its zone on the start alone. Such a value
  # is meant on the same clock.
  defp in_zone_of(property, %{timezone: zone}) when is_binary(zone),
    do: if(floating?(property), do: %{property | timezone: zone}, else: property)

  defp in_zone_of(property, _dtstart), do: property

  # A floating start and an end in a zone cannot be compared until the start is
  # placed, which `ICalNormaliser.FloatingTimes` does.
  defp settle_placed_end(%{floating: true, floating_end: false} = event), do: event
  defp settle_placed_end(event), do: settle_end(event)

  @doc """
  A timed event as parsed, given an hour when its end comes before its start.
  Nobody can say how long it was meant to be, and left as it is it would take
  up no time at all.
  """
  @spec settle_end(map()) :: map()
  def settle_end(%{start_time: %DateTime{} = starts, end_time: %DateTime{} = ends} = event) do
    if DateTime.before?(ends, starts),
      do: Map.merge(event, %{end_time: default_end(starts), duration_defaulted: true}),
      else: event
  end

  def settle_end(event), do: event

  defp default_end(starts), do: DateTime.add(starts, 1, :hour)

  defp extract_attendees(lines) do
    lines
    |> Enum.filter(&String.starts_with?(&1, "ATTENDEE"))
    |> Enum.map(&parse_attendee_line/1)
    |> Enum.reject(fn a -> is_nil(a["email"]) end)
  end

  # RFC 5545 §3.8.4.2 — `CONTACT`, as `Properties.build_attendee_lines/2`
  # writes a guest on a server that would invite an `ATTENDEE` itself
  # (`CalDAV.Scheduling`'s `:contact` mode): `Name <address>`, or the address
  # alone. With an attendee's `"email"` and `"name"` but no reply, which a
  # `CONTACT` cannot carry, so the normaliser can take them for an event's
  # guests where they are (see `ICalNormaliser`); a value naming no address
  # is left out. The property name is matched in any case, and the value is
  # taken after the first colon outside quotes, so a quoted `ALTREP` URI in
  # the parameters does not end up in the name.
  defp extract_contacts(lines) do
    lines
    |> Enum.filter(&(ContentLines.property_name(&1) == "CONTACT"))
    |> Enum.map(fn line ->
      {_name_and_params, value} = ContentLines.split_value(line)
      decode_value(value)
    end)
    |> Enum.map(&parse_contact/1)
    |> Enum.reject(&is_nil/1)
  end

  # The address may come as a `mailto:` URI, as an `ATTENDEE` carries it, in
  # any case (RFC 3986 §3.1), and is matched without it.
  defp parse_contact(value) do
    case Regex.run(~r/^(.*?)\s*<(?:mailto:)?([^<>\s]+@[^<>\s]+)>$/i, value) do
      [_match, name, email] ->
        %{"email" => email, "name" => blank_to_nil(name)}

      nil ->
        case Regex.run(~r/^(?:mailto:)?([^<>\s]+@[^<>\s]+)$/i, value) do
          [_match, email] -> %{"email" => email, "name" => nil}
          nil -> nil
        end
    end
  end

  defp blank_to_nil(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # RFC 5545 §3.8.4.3 — a VEVENT carries at most one ORGANIZER. Returns the
  # same `"email"`/`"name"` shape as an attendee so downstream normalisers can
  # treat the two alike, or `nil` when the property is absent.
  defp extract_organizer(lines) do
    line =
      Enum.find(lines, fn line ->
        String.starts_with?(line, "ORGANIZER:") or String.starts_with?(line, "ORGANIZER;")
      end)

    case line do
      nil -> nil
      line -> %{"email" => calendar_user_address(line), "name" => common_name(line)}
    end
  end

  defp parse_attendee_line(line) do
    %{
      "email" => calendar_user_address(line),
      "name" => common_name(line),
      "status" => partstat(line),
      "rsvp" => rsvp(line)
    }
  end

  defp calendar_user_address(line) do
    {_name_and_params, value} = ContentLines.split_value(line)

    case Regex.run(~r/(?:^|:)mailto:(.+)$/i, value) do
      [_match, addr] -> String.trim(addr)
      nil -> nil
    end
  end

  # A parameter value has no escapes (RFC 5545 §3.2), but calendars hold names
  # whose commas are escaped as in a text, some of them written by Tymeslot.
  defp common_name(line) do
    case user_parameter(line, "CN") do
      name when name in [nil, ""] -> nil
      name -> String.replace(name, "\\,", ",")
    end
  end

  defp user_parameter(line, name),
    do: line |> ContentLines.split_value() |> elem(0) |> ContentLines.parameter(name)

  # RFC 5545 §3.2.17. Only an explicit `RSVP=FALSE` reads as `false`: the
  # standard makes it the default, but many organisers who do expect a reply
  # leave the parameter out, so an absent one says nothing either way.
  defp rsvp(line) do
    case user_parameter(line, "RSVP") do
      nil -> nil
      value -> String.upcase(value) != "FALSE"
    end
  end

  defp partstat(line) do
    case user_parameter(line, "PARTSTAT") do
      nil -> nil
      status -> String.downcase(status)
    end
  end

  defp extract_recurrence_id(lines) do
    line =
      Enum.find(lines, fn line ->
        String.starts_with?(line, "RECURRENCE-ID:") or
          String.starts_with?(line, "RECURRENCE-ID;")
      end)

    case line do
      nil -> nil
      line -> line |> ContentLines.split_value() |> elem(1) |> String.trim()
    end
  end

  defp zoned_recurrence_id(lines, vtimezones) do
    line = Enum.find(lines, &property_line?(&1, "RECURRENCE-ID"))
    line && zoned_instant(line, vtimezones)
  end

  @doc """
  The instant in UTC that the date property `line` names on the clock of its
  `TZID`: by the time zone database, or for a zone it lacks by `vtimezones`, those
  the document defines (`VTimezone.parse/1`). `nil` for a line without a `TZID`
  or with one that neither explains, and for a value that is no date-time.
  """
  @spec zoned_instant(String.t(), %{optional(String.t()) => VTimezone.t()}) :: DateTime.t() | nil
  def zoned_instant(line, vtimezones) do
    with %{timezone: zone} = property when is_binary(zone) <- datetime_property(line),
         nil <- zone_unread(property, vtimezones),
         %DateTime{} = at <- parse_datetime_property(property, vtimezones) do
      at
    else
      _no_instant -> nil
    end
  end

  # RFC 5545 §3.2.13 — `RANGE=THISANDFUTURE` on a `RECURRENCE-ID` means the
  # override applies to the targeted instance *and every later instance*, not
  # just the single occurrence. Only the parametered form (`RECURRENCE-ID;…`)
  # can carry it; the bare `RECURRENCE-ID:` form never does. Returns
  # `:this_and_future` or `nil`.
  defp extract_recurrence_id_range(lines) do
    line = Enum.find(lines, &String.starts_with?(&1, "RECURRENCE-ID;"))

    with line when is_binary(line) <- line,
         {name_and_params, _value} = ContentLines.split_value(line),
         range when is_binary(range) <- ContentLines.parameter(name_and_params, "RANGE"),
         "THISANDFUTURE" <- String.upcase(range) do
      :this_and_future
    else
      _no_range -> nil
    end
  end

  # A property whose value is one of a set of names, which RFC 5545 §3.1 has
  # read in any case.
  defp enumerated_property(lines, property_name) do
    with value when is_binary(value) <- extract_property(lines, property_name),
         do: String.upcase(value)
  end

  defp normalize_transp("TRANSPARENT"), do: "transparent"
  defp normalize_transp("OPAQUE"), do: "opaque"
  defp normalize_transp(other), do: other

  defp extract_property(lines, property_name) do
    line =
      Enum.find(lines, &property_line?(&1, property_name))

    case line do
      nil ->
        nil

      line ->
        line |> ContentLines.split_value() |> elem(1) |> decode_value()
    end
  end

  defp extract_datetime_property(lines, property_name) do
    line = Enum.find(lines, &property_line?(&1, property_name))
    line && datetime_property(line)
  end

  defp datetime_property(line) do
    {name_and_params, value} = ContentLines.split_value(line)
    %{value: String.trim(value), timezone: timezone_param(name_and_params)}
  end

  # RFC 5545 §3.2.18 permits both quoted (`TZID="Europe/Brussels"`) and
  # unquoted (`TZID=Europe/Brussels`) forms. Zimbra emits the quoted form;
  # Sabre/vobject, Radicale pass-through, and Tymeslot's own writer emit
  # unquoted. `Timezones.sanitize/1` handles both, plus Windows zone names
  # that can leak in through user-imported ICS files.
  defp timezone_param(name_and_params),
    do: name_and_params |> ContentLines.tzid() |> Timezones.sanitize()

  defp decode_value(value), do: value |> String.trim() |> ContentLines.unescape()

  defp parse_datetime_property(nil, _vtimezones), do: nil

  defp parse_datetime_property(%{value: value, timezone: timezone}, vtimezones) do
    with {:ok, %NaiveDateTime{} = naive} <- ICal.parse_ical_datetime(value),
         {:ok, datetime} <- wall_clock_to_utc(naive, timezone, vtimezones) do
      datetime
    else
      # All-day (YYYYMMDD) values, and anything unreadable as nil
      _not_a_datetime -> all_day_date(value)
    end
  end

  # A wall-clock time in a property's TZID, as a UTC DateTime: through the
  # file's VTIMEZONE when it overrides the zone, else the time zone database.
  defp wall_clock_to_utc(naive, timezone, vtimezones) do
    case vtimezones do
      %{^timezone => own} -> {:ok, VTimezone.to_utc(own, naive)}
      _known_or_none -> DateTimeUtils.convert_to_utc(naive, timezone)
    end
  end

  defp own_zone(%DateTime{}, %{timezone: timezone}, vtimezones), do: vtimezones[timezone]
  defp own_zone(_not_timed, _dtstart, _vtimezones), do: nil

  # Why the times of an event were read at a guess, or `nil`. The normaliser
  # reports it, as it reports the events it skips.
  defp zone_gap(properties, vtimezones),
    do: Enum.find_value(properties, &zone_unread(&1, vtimezones))

  defp zone_unread(%{value: value, timezone: timezone}, vtimezones) when is_binary(timezone) do
    cond do
      not String.match?(value, ~r/T\d{6}$/) or VTimezone.database_knows?(timezone) -> nil
      not is_map_key(vtimezones, timezone) -> "unknown time zone"
      not vtimezones[timezone].readable? -> "unreadable time zone definition"
      true -> nil
    end
  end

  defp zone_unread(_no_zone, _vtimezones), do: nil

  defp all_day_date(value) do
    with true <- is_binary(value),
         true <- String.match?(value, ~r/^\d{8}$/),
         <<y1::binary-size(4), m1::binary-size(2), d1::binary-size(2)>> <- value,
         {year, ""} <- Integer.parse(y1),
         {month, ""} <- Integer.parse(m1),
         {day, ""} <- Integer.parse(d1),
         {:ok, date} <- Date.new(year, month, day) do
      date
    else
      _error -> nil
    end
  end

  # The end an event's DTSTART and DURATION give when it has no DTEND, and
  # whether DURATION was unreadable so the default length stands in for it.
  defp calculate_end_time(nil, _duration, _dtstart, _vtimezones), do: {nil, false}

  # RFC 5545 §3.6.1: with neither DTEND nor DURATION, a DATE-TIME DTSTART
  # ends where it starts, and a DATE one takes up that whole day.
  defp calculate_end_time(%DateTime{} = start_time, nil, _dtstart, _vtimezones),
    do: {start_time, false}

  defp calculate_end_time(%Date{} = start_time, nil, _dtstart, _vtimezones),
    do: {Date.add(start_time, 1), false}

  # RFC 5545 §3.3.6: a duration's days are nominal and its time part exact,
  # so the days move DTSTART's wall-clock time on in its own zone (`P1D`
  # across a DST change is still the same time the next day), and only then
  # the hours, minutes and seconds are added as elapsed time.
  defp calculate_end_time(%DateTime{} = start_time, duration_str, dtstart, vtimezones) do
    case Duration.parse_nominal(duration_str) do
      {:ok, {days, seconds}} ->
        end_time =
          start_time
          |> add_nominal_days(days, dtstart, vtimezones)
          |> DateTime.add(seconds, :second)

        {end_time, false}

      {:error, _reason} ->
        {default_end(start_time), true}
    end
  end

  # An all-day event spans whole days: its time part counts in whole days too,
  # a part day rounding up (`PT48H` is two days, `P1DT12H` also two).
  defp calculate_end_time(%Date{} = start_time, duration_str, _dtstart, _vtimezones) do
    case Duration.parse_nominal(duration_str) do
      {:ok, {days, seconds}} ->
        days = days + div(seconds + 86_399, 86_400)
        {Date.add(start_time, max(days, 1)), false}

      {:error, _reason} ->
        {Date.add(start_time, 1), true}
    end
  end

  defp nominal_length(%DateTime{}, duration_str) when is_binary(duration_str) do
    case Duration.parse_nominal(duration_str) do
      {:ok, {days, _seconds} = length} when days > 0 -> length
      _exact_or_unreadable -> nil
    end
  end

  defp nominal_length(_start_time, _duration), do: nil

  defp add_nominal_days(start_time, 0, _dtstart, _vtimezones), do: start_time

  defp add_nominal_days(start_time, days, %{value: value, timezone: timezone}, vtimezones) do
    with {:ok, %NaiveDateTime{} = naive} <- ICal.parse_ical_datetime(value),
         {:ok, end_time} <-
           wall_clock_to_utc(NaiveDateTime.add(naive, days, :day), timezone, vtimezones) do
      end_time
    else
      _unresolved -> DateTime.add(start_time, days, :day)
    end
  end

  # EXDATE and RDATE: any number of lines, each a comma-separated list, each
  # value read as DTSTART is (its TZID, VALUE=DATE, or UTC), and in DTSTART's
  # zone when it names none. Each date comes with whether it is floating, and is
  # `nil` when it cannot be read. A period (RDATE) is read by its start, and
  # comes with its length besides.
  defp extract_date_list(lines, property, dtstart, all_day?, vtimezones) do
    lines
    |> Enum.filter(&property_line?(&1, property))
    |> Enum.flat_map(fn line ->
      {name_and_params, value} = ContentLines.split_value(line)
      timezone = timezone_param(name_and_params)

      value
      |> String.trim()
      |> String.split(",", trim: true)
      |> Enum.map(fn str ->
        [value | period_end] = String.split(str, "/", parts: 2)
        listed = in_zone_of(%{value: String.trim(value), timezone: timezone}, dtstart)
        date = parse_datetime_property(listed, vtimezones)

        %{
          date: if(all_day?, do: written_date(date, listed), else: date),
          floating?: floating?(listed),
          length: period_length(date, period_end, listed, vtimezones)
        }
      end)
    end)
  end

  # An all-day event has no time in any zone, so a date-time listed for one
  # names the day it is written with: midnight in Berlin is still the day before
  # in UTC.
  defp written_date(%DateTime{}, %{value: <<day::binary-size(8), _time::binary>>}),
    do: all_day_date(day)

  defp written_date(date, _listed), do: date

  # The seconds from the start of a period to its end, which it gives as a
  # date-time or as a duration (RFC 5545 §3.3.9), `:unreadable` when it cannot
  # be told, and `nil` for a date that is no period.
  defp period_length(_start, [], _listed, _vtimezones), do: nil

  defp period_length(start, [value], listed, vtimezones) do
    listed_end = %{listed | value: String.trim(value)}

    with nil <- parse_datetime_property(listed_end, vtimezones),
         {end_time, false} <- calculate_end_time(start, listed_end.value, listed, vtimezones) do
      seconds_between(start, end_time)
    else
      {_default_end, true} -> :unreadable
      end_time -> seconds_between(start, end_time)
    end
  end

  defp seconds_between(%DateTime{} = from, %DateTime{} = to), do: DateTime.diff(to, from)

  defp seconds_between(%Date{} = from, %Date{} = to),
    do: Date.diff(to, from) * 86_400

  defp seconds_between(_from, _to), do: :unreadable

  # Why the RDATE lines are read only in part, or `nil`. The normaliser
  # reports it, as it reports the events it skips. A period lasts as long as it
  # says, and not as long as the event (RFC 5545 §5, item 2), but every
  # occurrence of a series is given the event's length.
  defp put_rdate_gap(event, rdates) do
    lasts = [nil, seconds_between(event.start_time, event.end_time)]

    gap =
      cond do
        Enum.any?(rdates, &is_nil(&1.date)) ->
          "unreadable RDATE"

        Enum.any?(rdates, &(&1.length not in lasts)) ->
          "RDATE periods given the event's own length"

        true ->
          nil
      end

    Map.put(event, :rdate_gap, gap)
  end

  defp dates(listed), do: for(%{date: date} when date != nil <- listed, do: date)

  defp fixed_dates(listed),
    do: for(%{date: %DateTime{} = date, floating?: false} <- listed, do: date)
end
