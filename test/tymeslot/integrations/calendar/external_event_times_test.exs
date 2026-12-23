defmodule Tymeslot.Integrations.Calendar.ExternalEventTimesTest do
  @moduledoc """
  The hours an event in a subscribed feed or a CalDAV calendar takes, on the
  booking page and on submit, for the forms of time that say least about where
  they are.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :calendar
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.ExternalCalendarHelpers

  for kind <- [:feed, :caldav] do
    describe "an event in a zone named as Outlook displays it (#{kind})" do
      test "takes its own hour, not the one it would be in UTC" do
        host = external_calendar_host(timezone: "Europe/Berlin")
        day = Date.to_iso8601(host.date, :basic)

        connect_calendar(host, unquote(kind), """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VTIMEZONE
        TZID:(UTC+01:00) Amsterdam\\, Berlin\\, Bern\\, Rome\\, Stockholm\\, Vienna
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
        UID:board@example.com
        DTSTART;TZID="(UTC+01:00) Amsterdam, Berlin, Bern, Rome, Stockholm, Vienna":#{day}T130000
        DTEND;TZID="(UTC+01:00) Amsterdam, Berlin, Bern, Rome, Stockholm, Vienna":#{day}T133000
        SUMMARY:Board
        END:VEVENT
        END:VCALENDAR
        """)

        slots = offered_slots(host, host.date)
        refute "1:00 PM" in slots
        assert "12:00 PM" in slots
        assert "2:00 PM" in slots
        assert "3:00 PM" in slots

        assert {:error, :slot_taken} = book_slot(host, host.date, "1:00 PM")
        assert {:ok, _meeting} = book_slot(host, host.date, "2:00 PM")
      end
    end
  end
end
