defmodule Tymeslot.Integrations.Calendar.ICalParserDisplayNameTzidTest do
  @moduledoc """
  Outlook's display names as time zone names, such as
  `(UTC+01:00) Amsterdam, Berlin`: they hold a colon, which separates a
  property's value from its parameters, and commas, which the zone's
  definition may escape while a parameter never does.
  """

  use ExUnit.Case, async: true
  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.ICalParser

  @name "(UTC+01:00) Amsterdam, Berlin, Bern, Rome, Stockholm, Vienna"
  @escaped "(UTC+01:00) Amsterdam\\, Berlin\\, Bern\\, Rome\\, Stockholm\\, Vienna"

  defp document(definition, properties) do
    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VTIMEZONE
    #{definition}
    BEGIN:STANDARD
    DTSTART:16010101T030000
    TZOFFSETFROM:+0200
    TZOFFSETTO:+0100
    RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=-1SU;BYMONTH=10
    END:STANDARD
    BEGIN:DAYLIGHT
    DTSTART:16010101T020000
    TZOFFSETFROM:+0100
    TZOFFSETTO:+0200
    RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=-1SU;BYMONTH=3
    END:DAYLIGHT
    END:VTIMEZONE
    BEGIN:VEVENT
    UID:display-name@example.com
    #{properties}
    END:VEVENT
    END:VCALENDAR
    """
  end

  for {form, definition} <- [
        {"plain commas", "TZID:#{@name}"},
        {"escaped commas", "TZID:#{@escaped}"},
        {"a folded name",
         "TZID:(UTC+01:00) Amsterdam\\, Berlin\\, Bern\\, Rome\\, Sto\n ckholm\\, Vienna"}
      ] do
    test "every date of an event is read in a zone defined with #{form}" do
      zone = ~s(TZID="#{@name}")

      properties = """
      DTSTART;#{zone}:20260504T100000
      DTEND;#{zone}:20260504T113000
      RRULE:FREQ=WEEKLY
      EXDATE;#{zone}:20260511T100000,20261102T100000
      RDATE;VALUE=DATE-TIME;#{zone}:20260506T100000
      """

      assert {:ok, [event]} =
               unquote(definition) |> document(properties) |> ICalParser.parse()

      assert event.timezone == @name
      assert event.start_time == ~U[2026-05-04 08:00:00Z]
      assert event.end_time == ~U[2026-05-04 09:30:00Z]
      assert event.exdates == [~U[2026-05-11 08:00:00Z], ~U[2026-11-02 09:00:00Z]]
      assert event.rdates == [~U[2026-05-06 08:00:00Z]]
    end
  end

  test "a changed occurrence is matched by its slot in the zone" do
    properties = """
    RECURRENCE-ID;RANGE=THISANDFUTURE;TZID="#{@name}":20260511T100000
    DTSTART;TZID="#{@name}":20260511T140000
    """

    assert {:ok, [event]} = "TZID:#{@escaped}" |> document(properties) |> ICalParser.parse()

    assert event.recurrence_id == "20260511T100000"
    assert event.recurrence_id_at == ~U[2026-05-11 08:00:00Z]
    assert event.recurrence_id_range == :this_and_future
    assert event.start_time == ~U[2026-05-11 12:00:00Z]
  end

  # Neither is valid, and both state which zone and which time they mean.
  test "a name written without quotes, or missing one of them, is still read" do
    for zone <- [@name, ~s("#{@name})] do
      properties = "DTSTART;TZID=#{zone}:20260504T100000"

      assert {:ok, [%{start_time: ~U[2026-05-04 08:00:00Z], timezone: @name}]} =
               "TZID:#{@escaped}" |> document(properties) |> ICalParser.parse()
    end
  end

  test "a missing quote elsewhere leaves the property's value readable" do
    properties = """
    DTSTART:20260504T100000Z
    SUMMARY;ALTREP="cid:part1:Board meeting
    LOCATION;ALTREP="https://example.com/rooms;1":Room 1
    """

    assert {:ok, [event]} = "TZID:#{@name}" |> document(properties) |> ICalParser.parse()
    assert event.summary == "part1:Board meeting"
    assert event.location == "Room 1"
  end
end
