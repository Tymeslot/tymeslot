defmodule Tymeslot.Integrations.Calendar.ICalParserCaseTest do
  @moduledoc """
  RFC 5545 §3.1 and §3.5 ignore the case of property and parameter names and
  of enumerated values, so a calendar written in lower case reads as the same
  one in upper case does.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.ICalParser

  @lines [
    "BEGIN:VCALENDAR",
    "VERSION:2.0",
    "BEGIN:VTIMEZONE",
    "TZID:House Time",
    "BEGIN:STANDARD",
    "DTSTART:19700101T000000",
    "TZOFFSETFROM:+0300",
    "TZOFFSETTO:+0300",
    "END:STANDARD",
    "END:VTIMEZONE",
    "BEGIN:VEVENT",
    "UID:Rota-1@Example.com",
    "DTSTART;TZID=House Time:20300115T100000",
    "DTEND;TZID=House Time:20300115T110000",
    "RRULE:FREQ=DAILY;COUNT=3",
    "EXDATE;TZID=House Time:20300116T100000",
    "RDATE;TZID=House Time:20300120T100000",
    "SUMMARY:Rota: Early Shift",
    "TRANSP:TRANSPARENT",
    "STATUS:TENTATIVE",
    "CLASS:PRIVATE",
    "ORGANIZER;CN=Sam Lee:mailto:Sam@example.com",
    "ATTENDEE;CN=Kim Roe;PARTSTAT=ACCEPTED:mailto:Kim@example.com",
    "BEGIN:VALARM",
    "ACTION:DISPLAY",
    "DESCRIPTION:Alarm text",
    "TRIGGER:-PT15M",
    "END:VALARM",
    "END:VEVENT",
    "BEGIN:VEVENT",
    "UID:Rota-1@Example.com",
    "RECURRENCE-ID;TZID=House Time:20300117T100000",
    "DTSTART;TZID=House Time:20300117T140000",
    "DURATION:PT30M",
    "END:VEVENT",
    "END:VCALENDAR"
  ]

  defp document(lines), do: Enum.join(lines, "\r\n") <> "\r\n"

  # The names before a line's value, and nothing after them.
  defp with_names(lines, change) do
    Enum.map(lines, fn
      "BEGIN:" <> name ->
        change.("BEGIN:" <> name)

      "END:" <> name ->
        change.("END:" <> name)

      line ->
        [name] = Regex.run(~r/^[A-Z-]+/, line)
        String.replace_prefix(line, name, change.(name))
    end)
  end

  test "reads the names of components and properties in lower case" do
    assert {:ok, [%{summary: "Rota: Early Shift"}, _override] = events} =
             ICalParser.parse(document(@lines))

    assert @lines |> with_names(&String.downcase/1) |> document() |> ICalParser.parse() ==
             {:ok, events}
  end

  test "reads them in mixed case" do
    {:ok, events} = ICalParser.parse(document(@lines))

    assert @lines |> with_names(&String.capitalize/1) |> document() |> ICalParser.parse() ==
             {:ok, events}
  end

  test "reads enumerated values in any case" do
    lines = [
      "BEGIN:VCALENDAR",
      "BEGIN:VEVENT",
      "UID:one",
      "DTSTART:20300115T100000Z",
      "TRANSP:Transparent",
      "STATUS:Cancelled",
      "CLASS:private",
      "END:VEVENT",
      "END:VCALENDAR"
    ]

    assert {:ok, [%{transparency: "transparent", status: "CANCELLED", class: "PRIVATE"}]} =
             ICalParser.parse(document(lines))
  end

  test "leaves text that only looks like a name alone" do
    lines = [
      "BEGIN:VCALENDAR",
      "BEGIN:VEVENT",
      "uid:one",
      "dtstart:20300115T100000Z",
      "summary:Notes",
      "description:first\\n",
      " uid: not a property\\nlocation: nor this",
      "END:VEVENT",
      "END:VCALENDAR"
    ]

    assert {:ok, [event]} = ICalParser.parse(document(lines))
    assert event.uid == "one"
    assert event.location == nil
    assert event.description == "first\nuid: not a property\nlocation: nor this"
  end
end
