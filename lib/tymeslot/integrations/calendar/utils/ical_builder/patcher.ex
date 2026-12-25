defmodule Tymeslot.Integrations.Calendar.ICalBuilder.Patcher do
  @moduledoc """
  Property-level patching of a stored iCalendar document.

  `ICalBuilder.build_simple_event/3` serialises the whole event from
  Tymeslot's payload, which is right for an event Tymeslot authored and wrong
  for one it merely synced: everything the payload does not model (`ATTENDEE`
  and its `PARTSTAT`/`ROLE`/`RSVP` parameters, `CATEGORIES`, `SEQUENCE`,
  `X-` properties, an `ORGANIZER` the server set) disappears from the
  organiser's calendar the moment the event is edited.

  This module rewrites only the properties the payload carries, in place, and
  leaves every other line of the document exactly as the server returned it.

  ## What is patched

  Each payload key owns one property (`:summary` → `SUMMARY`, `:start_time` →
  `DTSTART`, ...). A key the payload does not carry leaves its property alone;
  a key it carries with an empty value deletes the property, so clearing a
  field in the grid clears it on the server too. Reminders are the one
  subcomponent; see *Reminders* below.

  ## What is left alone

    * Components other than `VEVENT`. A `VTIMEZONE` carries its own `DTSTART`
      and `RRULE` for each `STANDARD`/`DAYLIGHT` subcomponent; patching those
      would corrupt the timezone definition.
    * `VEVENT`s carrying a `RECURRENCE-ID`. Those are overrides of single
      occurrences with their own timing; only the master event of the series
      is patched.
    * The attendee list, unless the payload carries `:attendees`. A payload
      without the key has no opinion about who the event is with, and every
      `ATTENDEE`, `CONTACT` and `X-TYMESLOT-ATTENDEES` line stays exactly as
      the server returned it.

  ## Attendees

  A payload that carries `:attendees` states the complete new list, so a
  guest removed in the grid is removed from the document too. It is merged
  into the stored `ATTENDEE` lines rather than written over them:

    * A guest who stays keeps their stored line verbatim, `PARTSTAT`, `ROLE`,
      `RSVP`, `CN` and `SCHEDULE-AGENT` included. The cached attendee map does
      not hold those parameters for CalDAV, so rebuilding the line from it
      would reset every reply.
    * A guest who is gone loses their line. Addresses are compared without
      regard to case, as the grid compares them.
    * A guest who is new is written the way the caller's `mode` says (see
      `CalDAV.Scheduling`): `ATTENDEE;SCHEDULE-AGENT=CLIENT` in `:attendee`
      mode, so the server stores them without mailing them, since Tymeslot
      sends its own invitation.
    * An `ATTENDEE` whose address is not a `mailto:` URI (a room, a group, a
      `urn:uuid:` principal) cannot be named by the payload's list, which the
      sync builds from `mailto:` addresses only, and is kept.
    * In `{:organiser_attendee, _}` mode the `ATTENDEE` naming the account's
      owner (`Scheduling.owner_attendee_address/2`, read from the stored
      `ORGANIZER`) is kept whatever the list says, and in Tymeslot's own
      block is added when missing: that server adds its calendar's owner
      back under their primary address the moment the line goes. In
      Tymeslot's own block an `ATTENDEE` naming the organiser is dropped when
      the owner line carries another address, so an event listing the
      organiser beside the owner the server added loses the duplicate. An
      event someone else organised keeps the line naming its organiser.

  ## Reminders

  A payload that carries `:reminders` states the complete new list, and like
  the attendee list it is merged into the stored `VALARM` blocks rather than
  written over them. A reminder holds only a method and a lead time before
  the start, so an alarm rebuilt from one would lose whatever else it says
  (an email alarm's recipients, an `AUDIO` attachment, `ACKNOWLEDGED`, `X-`
  properties). Each stored alarm is read the way the sync reads it
  (`ICalNormaliser.alarm_reminder/1`):

    * An alarm a reminder cannot express (a `RELATED=END` or absolute
      trigger, one after the start) is never in the list, so it cannot have
      been removed from it, and is kept verbatim.
    * An alarm whose reading is still in the list keeps its stored block
      verbatim, each reminder in the list claiming one alarm. Because the
      reading is the sync's own, an alarm it reads approximately (an `AUDIO`
      alarm read as a pop-up, a lead time in seconds rounded to minutes)
      still matches the reminder the sync made of it.
    * An alarm whose reading is gone from the list is removed.
    * A reminder no stored alarm claims is appended as a new alarm.

  A payload without the key keeps every alarm.

  Tymeslot's own block, told apart by the `X-TYMESLOT-ATTENDEES` marker
  `build_simple_event/3` emits beside it or by the absence of any `ATTENDEE`
  at all, also has its `CONTACT` lines rewritten. In `:contact` mode such a
  block is rebuilt as `CONTACT` lines outright, so a document written under
  the other mode converges on the current one. A block the organiser's own
  client wrote keeps its `CONTACT` lines, and in `:contact` mode gains no new
  ones either: a `CONTACT` added to a document whose `CONTACT` lines this
  module does not own could never be taken away again.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.Scheduling
  alias Tymeslot.Integrations.Calendar.ICalBuilder
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Alarms
  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Format
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Properties
  alias Tymeslot.Integrations.Calendar.ICalBuilder.TimeZoneComponent
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.Reminder

  @doc """
  Applies the property changes `event_data` describes to `raw_ical`.

  Returns the patched document, folded per RFC 5545 §3.1. A document with no
  `VEVENT` comes back unchanged; callers that need a document in that case
  build one with `ICalBuilder.build_simple_event/3` instead.

  A payload that writes a timed series in its zone
  (`TimeZoneComponent.series_zone/1`), as when a rule is added to a single
  event, writes `DTSTART`, `DTEND` and `EXDATE` as wall clocks in that zone,
  as `ICalBuilder.build_simple_event/3` does, and adds the zone's
  `VTIMEZONE` unless the document already has one for it.
  """
  @spec patch(String.t(), map(), Scheduling.mode()) :: String.t()
  def patch(raw_ical, event_data, mode \\ :contact)
      when is_binary(raw_ical) and is_map(event_data) do
    zone = TimeZoneComponent.series_zone(event_data)
    patch_set = build_patch_set(event_data, mode, zone)

    raw_ical
    |> ContentLines.split()
    |> patch_components(patch_set)
    |> with_time_zone(event_data, zone)
    |> ContentLines.join()
  end

  @doc """
  Applies the property changes `event_data` describes to one `VEVENT`, given
  as the unfolded content lines between its `BEGIN:VEVENT` and `END:VEVENT`,
  and returns its new lines. Unlike `patch/3` it patches the event it is
  given whether or not that is an occurrence override: it is how
  `ICalBuilder.Series` writes the fields of one occurrence.

  Every key is serialised exactly as `patch/3` serialises it, timing
  included, so a caller editing an override leaves `:start_time`,
  `:end_time`, `:recurrence_rule` and `:recurrence_exceptions` out: those are
  written here as the master of a series writes them, which an override must
  not be.
  """
  @spec patch_vevent([String.t()], map(), Scheduling.mode()) :: [String.t()]
  def patch_vevent(body, event_data, mode \\ :contact)
      when is_list(body) and is_map(event_data),
      do: apply_patch_set(body, build_patch_set(event_data, mode, nil))

  # A patch set is the list of {properties it replaces, replacement lines} the
  # payload asks for, plus the reminders decision, computed once for the whole
  # document.
  defp build_patch_set(event_data, mode, zone) do
    entries =
      Enum.reject(
        [
          {["DTSTAMP"], "DTSTAMP:#{Format.format_datetime(DateTime.utc_now())}"},
          timing_entry(event_data, :start_time, ["DTSTART"], &Properties.build_dtstart(&1, zone)),
          # RFC 5545 §3.6.1 allows DTEND or DURATION, never both, so a stored
          # DURATION has to go when DTEND arrives.
          timing_entry(
            event_data,
            :end_time,
            ["DTEND", "DURATION"],
            &Properties.build_dtend(&1, zone)
          ),
          text_entry(event_data, :summary, "SUMMARY"),
          text_entry(event_data, :description, "DESCRIPTION"),
          text_entry(event_data, :location, "LOCATION"),
          entry(event_data, :colour, ["COLOR"], &Properties.build_colour_line/1),
          entry(event_data, :recurrence_rule, ["RRULE"], &Properties.build_rrule_line/1),
          entry(
            event_data,
            :recurrence_exceptions,
            ["EXDATE"],
            &Properties.build_exdate(&1, zone)
          ),
          entry(event_data, :transparency, ["TRANSP"], &Properties.build_transp/1),
          entry(event_data, :status, ["STATUS"], &Properties.build_status/1),
          entry(event_data, :visibility, ["CLASS"], &Properties.build_class/1),
          entry(event_data, :conference_url, ["CONFERENCE"], &Properties.build_conference_line/1)
        ],
        &is_nil/1
      )

    %{entries: entries, event_data: event_data, mode: mode}
  end

  defp entry(event_data, key, properties, builder) do
    if Map.has_key?(event_data, key), do: {properties, builder.(event_data)}
  end

  # DTSTART and DTEND are the two properties a VEVENT cannot do without, so a
  # payload that carries the key with no value leaves the stored timing alone
  # rather than deleting it.
  defp timing_entry(event_data, key, properties, builder) do
    case Map.get(event_data, key) do
      nil -> nil
      _value -> {properties, builder.(event_data)}
    end
  end

  defp text_entry(event_data, key, property) do
    case Map.fetch(event_data, key) do
      {:ok, value} -> {[property], "#{property}:#{Format.escape_text(value || "")}"}
      :error -> nil
    end
  end

  # The zone's VTIMEZONE goes before the first VEVENT, where RFC 5545 readers
  # expect a component a TZID refers to, unless the document already defines
  # that TZID (another client's VTIMEZONE for it is kept as it is).
  defp with_time_zone(lines, _event_data, nil), do: lines

  defp with_time_zone(lines, event_data, zone) do
    if Enum.any?(lines, &defines_zone?(&1, zone)) do
      lines
    else
      {head, tail} = Enum.split_while(lines, &(&1 != "BEGIN:VEVENT"))
      head ++ (TimeZoneComponent.for_series(event_data, zone) || []) ++ tail
    end
  end

  defp defines_zone?(line, zone) do
    ContentLines.property_name(line) == "TZID" and
      line |> ContentLines.split_value() |> elem(1) == zone
  end

  defp patch_components([], _patch_set), do: []

  defp patch_components(["BEGIN:VEVENT" | rest], patch_set) do
    {body, remaining} = ContentLines.take_until(rest, "END:VEVENT")

    ["BEGIN:VEVENT"] ++
      patch_master(body, patch_set) ++
      ["END:VEVENT"] ++ patch_components(remaining, patch_set)
  end

  defp patch_components([line | rest], patch_set),
    do: [line | patch_components(rest, patch_set)]

  # An occurrence override carries the timing of its own instance; the payload
  # describes the series' master event, so applying it here would move every
  # exception onto the master's start.
  defp patch_master(body, patch_set) do
    if Enum.any?(body, &(ContentLines.property_name(&1) == "RECURRENCE-ID")),
      do: body,
      else: apply_patch_set(body, patch_set)
  end

  defp apply_patch_set(body, patch_set) do
    {properties, alarms} = split_alarms(body, [], [])

    entries = patch_set.entries ++ attendee_entries(properties, patch_set)
    replaced = MapSet.new(Enum.flat_map(entries, fn {names, _lines} -> names end))

    kept = Enum.reject(properties, &MapSet.member?(replaced, ContentLines.property_name(&1)))
    added = Enum.flat_map(entries, fn {_names, lines} -> content_lines(lines) end)

    kept ++ added ++ patched_alarms(alarms, properties, patch_set.event_data)
  end

  # Both spellings are always replaced in a block of Tymeslot's own, never just
  # the one being written, so a document Tymeslot wrote under the other mode,
  # or before this project emitted `ATTENDEE` at all, converges on the current
  # one instead of carrying the attendee twice.
  @rewritten_attendee_properties ["CONTACT", "ATTENDEE", "X-TYMESLOT-ATTENDEES"]

  # The same reading of an address as `ICalParser` applies when it builds the
  # cached attendee list, so a line and the attendee the sync made of it are
  # always recognised as one and the same.
  @mailto ~r/:mailto:(.+)$/i

  defp attendee_entries(properties, %{event_data: event_data, mode: mode}) do
    case Map.fetch(event_data, :attendees) do
      {:ok, attendees} when is_list(attendees) ->
        [attendee_entry(properties, attendees, event_data, mode, ours?(properties))]

      _no_opinion ->
        []
    end
  end

  defp attendee_entry(_properties, _attendees, event_data, :contact, true = _ours),
    do: {@rewritten_attendee_properties, Properties.build_attendee_lines(event_data, :contact)}

  defp attendee_entry(properties, attendees, _event_data, mode, ours) do
    organiser = organiser_address(properties, mode)
    owner = owner_address(organiser, mode)
    hosts = Enum.uniq([owner | kept_organiser(organiser, ours)])
    wanted = MapSet.new(hosts ++ Enum.map(attendees, &attendee_address/1))

    kept =
      Enum.filter(properties, fn line ->
        ContentLines.property_name(line) == "ATTENDEE" and keep_attendee_line?(line, wanted)
      end)

    present = MapSet.new(kept, &line_address/1)

    added =
      attendees
      |> Enum.reject(
        &(attendee_address(&1) in [nil, organiser, owner] or attendee_address(&1) in present)
      )
      |> Enum.uniq_by(&attendee_address/1)

    lines = kept ++ added_lines(added, missing_owner(organiser, owner, present, ours), mode, ours)

    {replaced_attendee_properties(ours), join_lines(lines ++ marker(lines, mode, ours))}
  end

  defp keep_attendee_line?(line, wanted) do
    case line_address(line) do
      nil -> true
      address -> address in wanted
    end
  end

  # Read from the document rather than the payload, which names the organiser
  # only when it rebuilds the event: `ORGANIZER` is never patched, so the
  # stored one is the event's.
  defp organiser_address(properties, {:organiser_attendee, _addresses}) do
    Enum.find_value(properties, fn line ->
      if ContentLines.property_name(line) == "ORGANIZER", do: line_address(line)
    end)
  end

  defp organiser_address(_properties, _mode), do: nil

  defp owner_address(organiser, {:organiser_attendee, addresses}),
    do: Scheduling.owner_attendee_address(organiser, addresses)

  defp owner_address(_organiser, _mode), do: nil

  # See the moduledoc: Tymeslot's own block keeps the organiser only as the
  # owner line, an event someone else organised keeps its organiser's line.
  defp kept_organiser(_organiser, true = _ours), do: []
  defp kept_organiser(organiser, false = _ours), do: [organiser]

  # Only Tymeslot's own block gains the owner's line. An event someone else
  # organised, synced into the grid, is theirs to describe. Answers the
  # organiser the line is rendered from: `Properties.build_attendee_lines/2`
  # picks the owner's address from it the same way.
  defp missing_owner(nil, _owner, _present, _ours), do: nil
  defp missing_owner(_organiser, _owner, _present, false = _ours), do: nil

  defp missing_owner(organiser, owner, present, true = _ours),
    do: if(owner in present, do: nil, else: organiser)

  # See the moduledoc: a `CONTACT` is only ever added where this module owns
  # the `CONTACT` lines, so a later removal can take it away again.
  defp added_lines(_added, _organiser, :contact, false = _ours), do: []

  defp added_lines(added, organiser, mode, _ours) do
    %{attendees: added, organizer_email: organiser}
    |> Properties.build_attendee_lines(mode)
    |> content_lines()
  end

  defp replaced_attendee_properties(true = _ours), do: @rewritten_attendee_properties
  defp replaced_attendee_properties(false = _ours), do: ["ATTENDEE"]

  defp marker(_lines, :contact, _ours), do: []

  defp marker(lines, _mode, true = _ours) do
    if Enum.any?(lines, &(ContentLines.property_name(&1) == "ATTENDEE")),
      do: [ICalBuilder.attendee_marker()],
      else: []
  end

  defp marker(_lines, _mode, _ours), do: []

  defp join_lines([]), do: nil
  defp join_lines(lines), do: Enum.join(lines, "\r\n")

  defp line_address(line) do
    case Regex.run(@mailto, line) do
      [_match, address] -> address |> String.trim() |> String.downcase()
      nil -> nil
    end
  end

  defp attendee_address(%{"email" => email}), do: normalise_address(email)
  defp attendee_address(%{email: email}), do: normalise_address(email)
  defp attendee_address(email) when is_binary(email), do: normalise_address(email)
  defp attendee_address(_other), do: nil

  defp normalise_address(email) when is_binary(email) and email != "",
    do: email |> String.trim() |> String.downcase()

  defp normalise_address(_missing), do: nil

  defp ours?(properties) do
    not advertises_attendees?(properties) or marked_ours?(properties)
  end

  defp advertises_attendees?(properties),
    do: Enum.any?(properties, &(ContentLines.property_name(&1) == "ATTENDEE"))

  defp marked_ours?(properties),
    do: Enum.any?(properties, &(ContentLines.property_name(&1) == "X-TYMESLOT-ATTENDEES"))

  defp patched_alarms(alarms, properties, event_data) do
    case Map.fetch(event_data, :reminders) do
      {:ok, reminders} ->
        wanted = Enum.map(List.wrap(reminders), &{reminder_key(&1), &1})
        {kept, unclaimed} = Enum.flat_map_reduce(alarms, wanted, &claim_alarm/2)

        added =
          Alarms.build_reminders(
            %{reminders: Enum.map(unclaimed, &elem(&1, 1))},
            alarm_email(alarms, properties, event_data)
          )

        Enum.concat(kept) ++ content_lines(added)

      :error ->
        Enum.concat(alarms)
    end
  end

  # See the moduledoc's *Reminders*. A reminder is compared by the `ACTION`
  # it is written with, so an SMS reminder, written as a DISPLAY alarm, is
  # the pop-up the sync reads back.
  defp claim_alarm(alarm, wanted) do
    case ICalNormaliser.alarm_reminder(alarm) do
      nil ->
        {[alarm], wanted}

      reminder ->
        case List.keytake(wanted, reminder_key(reminder), 0) do
          {_claimed, unclaimed} -> {[alarm], unclaimed}
          nil -> {[], wanted}
        end
    end
  end

  defp reminder_key(reminder),
    do: {Reminder.ical_action(Reminder.method(reminder)), Reminder.minutes_before(reminder)}

  # An EMAIL alarm must name its recipient and subject, which a reminder does
  # not hold, so they come from the stored document: the recipient of an
  # email alarm it already carries (the address the user chose in their
  # client), else the organiser, and the event's title. The stored `SUMMARY`
  # is still escaped, as the alarm's must be.
  defp alarm_email(alarms, properties, event_data) do
    %{
      recipient:
        Enum.find_value(alarms, &email_alarm_recipient/1) ||
          Map.get(event_data, :organizer_email) ||
          stored_address(ContentLines.find("ORGANIZER", properties)),
      summary:
        if(Map.has_key?(event_data, :summary),
          do: Format.escape_text(event_data.summary),
          else: stored_value(ContentLines.find("SUMMARY", properties))
        )
    }
  end

  defp email_alarm_recipient(alarm) do
    if String.upcase(stored_value(ContentLines.find("ACTION", alarm))) == "EMAIL",
      do: stored_address(ContentLines.find("ATTENDEE", alarm))
  end

  defp stored_address(nil), do: nil
  defp stored_address(line), do: line_address(line)

  defp stored_value(nil), do: ""
  defp stored_value(line), do: line |> ContentLines.split_value() |> elem(1)

  # VALARM is the only subcomponent a VEVENT may contain. Its own DESCRIPTION,
  # SUMMARY and DURATION lines must never be read as the event's, so the blocks
  # are lifted out before any property is matched.
  defp split_alarms([], properties, alarms),
    do: {Enum.reverse(properties), Enum.reverse(alarms)}

  defp split_alarms(["BEGIN:VALARM" | rest], properties, alarms) do
    {body, remaining} = ContentLines.take_until(rest, "END:VALARM")
    alarm = ["BEGIN:VALARM"] ++ body ++ ["END:VALARM"]
    split_alarms(remaining, properties, [alarm | alarms])
  end

  defp split_alarms([line | rest], properties, alarms),
    do: split_alarms(rest, [line | properties], alarms)

  # A serialiser may answer with several lines (attendees, alarms) or with
  # nothing at all, and Alarms uses bare newlines, so every replacement is
  # normalised to a list of content lines here.
  defp content_lines(nil), do: []
  defp content_lines(lines), do: String.split(lines, ~r/\r\n|\r|\n/, trim: true)
end
