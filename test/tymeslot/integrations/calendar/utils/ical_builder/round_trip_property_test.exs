defmodule Tymeslot.Integrations.Calendar.ICalBuilder.RoundTripPropertyTest do
  @moduledoc """
  Any event `ICalBuilder` writes reads back as the same event, in a document
  that keeps to RFC 5545 as raw text.

  The raw text is judged by this module's own strict reading of it: the
  parser, and `LineFolder.unfold_lines/1`, also accept a bare line feed, and
  so would hide one the builder had written.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.ICalBuilder
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Test.ScheduleGenerators

  property "an event reads back as it was written" do
    check all(event <- event(), mode <- member_of([:contact, :attendee])) do
      assert {:ok, [read]} = event |> build(mode) |> ICalParser.parse()

      assert read.uid == event.uid
      assert read.summary == as_read(event.summary)
      assert read.description == as_read(event[:description] || "")
      assert read.location == as_read(event[:location] || "")
      assert {read.start_time, read.end_time} == written_times(event)
      assert read.recurrence_rule == event[:recurrence_rule]
      assert Enum.sort(read.exdates) == event |> written_exceptions() |> Enum.sort()
      assert read.transparency == event[:transparency]
      assert read.status == upcase(event[:status])
      assert read.class == upcase(event[:visibility])

      assert Enum.map(read.valarm, & &1.trigger) ==
               Enum.map(event[:reminders] || [], &"-PT#{&1.minutes_before}M")

      assert people(read.organizer) == written_people(event[:organizer_email], event)
      guests = if mode == :contact, do: read.contacts, else: read.attendees
      assert Enum.map(guests, &people/1) == Enum.map(event[:attendees] || [], &guest/1)
    end
  end

  property "the document keeps to RFC 5545 as raw text" do
    check all(event <- event(), mode <- member_of([:contact, :attendee])) do
      document = build(event, mode)

      # Lines end in CRLF, and neither half of it stands alone (3.1).
      assert String.ends_with?(document, "\r\n")
      refute document |> String.replace("\r\n", "") |> String.contains?(["\r", "\n"])

      # No line is over 75 octets, and folding tears no character (3.1).
      lines = String.split(document, "\r\n")
      assert Enum.filter(lines, &(byte_size(&1) > 75)) == []
      assert Enum.reject(lines, &String.valid?/1) == []

      # Every component that begins ends, the innermost first (3.6).
      unfolded = document |> String.replace("\r\n ", "") |> String.split("\r\n", trim: true)
      assert Enum.reject(unfolded, &(&1 =~ ~r/^[A-Z-]+[;:]/)) == []
      assert Enum.reduce(unfolded, [], &nest/2) == []
    end
  end

  defp build(event, mode), do: ICalBuilder.build_simple_event(event.uid, event, mode)

  defp nest("BEGIN:" <> component, open), do: [component | open]
  defp nest("END:" <> component, [component | open]), do: open
  defp nest("END:" <> component, open), do: flunk("END:#{component} inside #{inspect(open)}")
  defp nest(_property, open), do: open

  # --- What the document should hold ---

  # Line endings are one line feed, and a value loses the spaces around it.
  defp as_read(text) do
    text
    |> String.replace("\r", "")
    |> String.replace(~r/\A[^\S\n]+|[^\S\n]+\z/u, "")
  end

  defp written_times(%{start_time: %Date{} = first, end_time: %Date{} = last}),
    do: {first, Enum.max([last, Date.add(first, 1)], Date)}

  defp written_times(%{start_time: starts, end_time: ends}), do: {utc(starts), utc(ends)}

  # A date excepted from a timed series is the occurrence of that day.
  defp written_exceptions(event) do
    for day <- event[:recurrence_exceptions] || [] do
      case event do
        %{start_time: %Date{}} -> day
        %{series_timezone: zone, start_time: starts} -> on_day(day, starts, zone)
        %{start_time: starts} -> on_day(day, starts, "Etc/UTC")
      end
    end
  end

  defp on_day(day, starts, zone) do
    time = starts |> DateTime.shift_zone!(zone) |> DateTime.to_time()
    day |> wall_clock(time, zone) |> utc()
  end

  defp utc(at), do: DateTime.shift_zone!(at, "Etc/UTC")

  defp upcase(nil), do: nil
  defp upcase(name), do: name |> to_string() |> String.upcase()

  defp people(nil), do: nil
  defp people(%{"email" => email, "name" => name}), do: {email, name}

  defp written_people(nil, _event), do: nil
  defp written_people(email, event), do: {email, event[:organizer_name]}

  defp guest(%{email: email, display_name: name}), do: {email, name}

  # --- Events ---

  defp event do
    gen all(
          uid <- string(:alphanumeric, min_length: 1, max_length: 90),
          summary <- text(),
          timing <- one_of([all_day(), timed(), all_day_series(), timed_series()]),
          details <-
            optional_map(%{
              description: text(),
              location: text(),
              transparency: member_of(["opaque", "transparent"]),
              status: member_of([:confirmed, :tentative, :cancelled]),
              visibility: member_of([:public, :private, :confidential]),
              conference_url: map(name(), &("https://meet.example.com/" <> URI.encode(&1))),
              reminders: list_of(reminder(), max_length: 3),
              attendees: list_of(guest(), max_length: 3)
            }),
          organizer <- one_of([constant(%{}), organizer()])
        ) do
      %{uid: uid, summary: summary}
      |> Map.merge(timing)
      |> Map.merge(details)
      |> Map.merge(organizer)
    end
  end

  # What people type, and what an iCalendar text has to escape or could be
  # mistaken for the document around it.
  defp text do
    [
      {3, filter(string(:printable, max_length: 40), &(not (&1 =~ ~r/[[:cntrl:]]/u)))},
      {2, string(:alphanumeric, max_length: 90)},
      {2, member_of(["Zürich", "Łódź", "会議", "👩‍👩‍👧", "é", "Größe"])},
      {3, member_of(["\n", "\r\n", "\\", ",", ";", ":", "\"", "\\n", "\\,", " ", "\t"])},
      {1, member_of(["\nEND:VEVENT\n", "BEGIN:VALARM", "\r\n ATTENDEE:mailto:x@example.com"])}
    ]
    |> frequency()
    |> list_of(max_length: 8)
    |> map(&Enum.join/1)
  end

  # One line, with something in it.
  defp name do
    one_of([
      string(:alphanumeric, min_length: 1),
      member_of(["Müller, Åsa", "Dr; Who: 12", "山田 太郎"])
    ])
  end

  defp address, do: map(string(:alphanumeric, min_length: 1), &(&1 <> "@example.com"))

  defp reminder do
    fixed_map(%{method: member_of([:popup, :email, :sms]), minutes_before: integer(0..40_320)})
  end

  defp guest, do: fixed_map(%{email: address(), display_name: one_of([constant(nil), name()])})

  defp organizer do
    fixed_map(%{organizer_email: address(), organizer_name: one_of([constant(nil), name()])})
  end

  defp all_day do
    gen all(first <- ScheduleGenerators.date(), days <- integer(0..10)) do
      %{all_day: true, start_time: first, end_time: Date.add(first, days)}
    end
  end

  defp timed do
    gen all(zone <- ScheduleGenerators.zone(), start <- start_in(zone), minutes <- minutes()) do
      %{start_time: start, end_time: DateTime.add(start, minutes, :minute)}
    end
  end

  defp all_day_series,
    do: map({all_day(), recurrence()}, fn {event, r} -> with_rule(event, r) end)

  # The end is written on the zone's clock too, where the second of two equal
  # hours cannot be told from the first.
  defp timed_series do
    gen all(
          zone <- ScheduleGenerators.zone(),
          start <- start_in(zone),
          minutes <- minutes(),
          ends = DateTime.add(start, minutes, :minute),
          wall_clock(DateTime.to_date(ends), DateTime.to_time(ends), zone) == ends,
          recurrence <- recurrence(),
          named <- member_of([%{series_timezone: zone}, %{}])
        ) do
      %{start_time: start, end_time: ends} |> Map.merge(named) |> with_rule(recurrence)
    end
  end

  defp recurrence do
    rules = ["FREQ=DAILY", "FREQ=WEEKLY;BYDAY=MO,WE;COUNT=12", "FREQ=MONTHLY;INTERVAL=2"]
    {member_of(rules), uniq_list_of(integer(1..400), max_length: 12)}
  end

  defp with_rule(%{start_time: start} = event, {rule, days}) do
    first = if is_struct(start, Date), do: start, else: DateTime.to_date(start)

    Map.merge(event, %{
      recurrence_rule: rule,
      recurrence_exceptions: Enum.map(days, &Date.add(first, &1))
    })
  end

  defp minutes, do: integer(1..3000)

  defp start_in(zone) do
    gen all(date <- ScheduleGenerators.date(), quarter <- integer(0..95)) do
      wall_clock(date, Time.add(~T[00:00:00], quarter * 15, :minute), zone)
    end
  end

  # The first of two equal times when the clocks go back, and the time as far
  # past the gap when they go forward.
  defp wall_clock(date, time, zone) do
    case DateTime.new(date, time, zone) do
      {:ok, at} -> at
      {:ambiguous, first, _second} -> first
      {:gap, _before, _after} -> DateTime.new!(date, Time.add(time, 3600), zone)
    end
  end
end
