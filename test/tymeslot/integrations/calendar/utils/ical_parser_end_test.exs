defmodule Tymeslot.Integrations.Calendar.ICalParserEndTest do
  @moduledoc """
  The end `ICalParser` gives an event whose own says too little: written
  without the zone of its start, or before it.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.ICalParser

  test "reads an end without a zone in the zone of the start" do
    ical_content = """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:clinic@example.com
    DTSTART;TZID=America/New_York:20300115T100000
    DTEND:20300115T110000
    EXDATE:20300122T100000,20300129T150000Z
    END:VEVENT
    END:VCALENDAR
    """

    assert {:ok, [event]} = ICalParser.parse(ical_content)
    assert event.start_time == ~U[2030-01-15 15:00:00Z]
    assert event.end_time == ~U[2030-01-15 16:00:00Z]
    assert event.exdates == [~U[2030-01-22 15:00:00Z], ~U[2030-01-29 15:00:00Z]]
    refute event.duration_defaulted
  end

  test "gives an hour to an event ending before it starts, and says it did" do
    ical_content = """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:clinic@example.com
    DTSTART:20300115T100000Z
    DTEND:20300115T090000Z
    END:VEVENT
    END:VCALENDAR
    """

    assert {:ok, [event]} = ICalParser.parse(ical_content)
    assert event.end_time == ~U[2030-01-15 11:00:00Z]
    assert event.duration_defaulted
  end
end
