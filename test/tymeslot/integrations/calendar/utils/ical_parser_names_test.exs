defmodule Tymeslot.Integrations.Calendar.ICalParserNamesTest do
  @moduledoc """
  The names of organisers and guests that hold the characters a parameter
  value ends at (RFC 5545 §3.2).
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.ICalParser

  test "reads names and addresses beside a colon, a semicolon or an escaped comma" do
    ical_content = """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:cn-marks@example.com
    DTSTART:20300115T100000Z
    DTEND:20300115T110000Z
    SUMMARY:Meeting
    ATTENDEE;CN="Sales: EMEA; PARTSTAT=DECLINED";PARTSTAT=ACCEPTED;RSVP=FALSE:mailto:a@example.com
    ATTENDEE;CN=Smith\\, John;PARTSTAT=ACCEPTED:mailto:b@example.com
    ATTENDEE;CN="x:mailto:y@example.com":mailto:c@example.com
    ATTENDEE;CN=Team: North:mailto:d@example.com
    ATTENDEE;CN="":mailto:e@example.com
    END:VEVENT
    END:VCALENDAR
    """

    assert {:ok, [event]} = ICalParser.parse(ical_content)

    assert Enum.map(event.attendees, &{&1["email"], &1["name"], &1["status"], &1["rsvp"]}) == [
             {"a@example.com", "Sales: EMEA; PARTSTAT=DECLINED", "accepted", false},
             {"b@example.com", "Smith, John", "accepted", nil},
             {"c@example.com", "x:mailto:y@example.com", nil, nil},
             {"d@example.com", "Team", nil, nil},
             {"e@example.com", nil, nil, nil}
           ]
  end
end
