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

  alias Tymeslot.Profiles

  for kind <- [:feed, :caldav] do
    describe "an event in a zone named as Outlook displays it (#{kind})" do
      test "takes its own hour, not the one it would be in UTC" do
        host = external_calendar_host(timezone: "Europe/Berlin")
        day = on(host.date)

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

    describe "an event that names no zone (#{kind})" do
      test "takes the hour it shows on the host's clock" do
        host = external_calendar_host(timezone: "Europe/Berlin")

        connect_calendar(host, unquote(kind), """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        UID:shift@example.com
        DTSTART:#{on(host.date)}T130000
        DTEND:#{on(host.date)}T133000
        SUMMARY:Shift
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

      test "takes its hour in every week of a series, with its exceptions" do
        host = external_calendar_host(timezone: "Europe/Berlin")
        [moved, cancelled, added] = for weeks <- 0..2, do: Date.add(host.date, 7 * weeks)

        connect_calendar(host, unquote(kind), """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        UID:timetable@example.com
        DTSTART:#{on(Date.add(host.date, -14))}T130000
        DTEND:#{on(Date.add(host.date, -14))}T133000
        RRULE:FREQ=WEEKLY
        EXDATE:#{on(cancelled)}T130000
        RDATE:#{on(added)}T160000
        SUMMARY:Timetable
        END:VEVENT
        BEGIN:VEVENT
        UID:timetable@example.com
        RECURRENCE-ID:#{on(moved)}T130000
        DTSTART:#{on(moved)}T150000
        DTEND:#{on(moved)}T153000
        SUMMARY:Timetable, later today
        END:VEVENT
        END:VCALENDAR
        """)

        assert taken(host, moved) == ["3:00 PM"]
        assert taken(host, cancelled) == []
        assert taken(host, added) == ["1:00 PM", "4:00 PM"]

        assert {:error, :slot_taken} = book_slot(host, moved, "3:00 PM")
        assert {:ok, _meeting} = book_slot(host, moved, "1:00 PM")
      end

      test "leaves alone the dates its series lists in a zone of their own" do
        host = external_calendar_host(timezone: "Europe/Berlin")
        [cancelled, added] = for weeks <- 0..1, do: Date.add(host.date, 7 * weeks)

        connect_calendar(host, unquote(kind), """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        UID:timetable@example.com
        DTSTART:#{on(Date.add(host.date, -14))}T130000
        DTEND:#{on(Date.add(host.date, -14))}T133000
        RRULE:FREQ=WEEKLY
        EXDATE;TZID=Europe/Berlin:#{on(cancelled)}T130000
        RDATE;TZID=Europe/Berlin:#{on(added)}T160000
        SUMMARY:Timetable
        END:VEVENT
        END:VCALENDAR
        """)

        assert taken(host, cancelled) == []
        assert taken(host, added) == ["1:00 PM", "4:00 PM"]
        assert {:ok, _meeting} = book_slot(host, cancelled, "1:00 PM")
      end

      test "takes the host's whole day when it runs from midnight to midnight" do
        host = external_calendar_host(timezone: "Pacific/Auckland")

        connect_calendar(host, unquote(kind), """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        UID:leave@example.com
        DTSTART:#{on(host.date)}T000000
        DTEND:#{on(Date.add(host.date, 1))}T000000
        SUMMARY:Leave
        END:VEVENT
        END:VCALENDAR
        """)

        assert offered_slots(host, host.date) == []
        assert offered_slots(host, Date.add(host.date, 7)) != []
        assert {:error, :slot_taken} = book_slot(host, host.date, "11:00 AM")
      end
    end
  end

  for kind <- [:feed, :caldav] do
    test "an end and exceptions without a zone are read in the zone of the start (#{kind})" do
      host = external_calendar_host(timezone: "America/New_York")
      [cancelled, added] = for weeks <- 0..1, do: Date.add(host.date, 7 * weeks)

      connect_calendar(host, unquote(kind), """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:clinic@example.com
      DTSTART;TZID=America/New_York:#{on(host.date)}T140000
      DTEND:#{on(host.date)}T153000
      SUMMARY:Clinic
      END:VEVENT
      BEGIN:VEVENT
      UID:rounds@example.com
      DTSTART;TZID=America/New_York:#{on(Date.add(host.date, -14))}T120000
      DTEND;TZID=America/New_York:#{on(Date.add(host.date, -14))}T123000
      RRULE:FREQ=WEEKLY
      EXDATE:#{on(cancelled)}T120000
      RDATE:#{on(added)}T160000
      SUMMARY:Rounds
      END:VEVENT
      END:VCALENDAR
      """)

      assert taken(host, cancelled) == ["2:00 PM", "3:00 PM"]
      assert taken(host, added) == ["12:00 PM", "4:00 PM"]

      assert {:error, :slot_taken} = book_slot(host, host.date, "2:00 PM")
      assert {:ok, _meeting} = book_slot(host, host.date, "12:00 PM")
    end

    test "a series that names no zone keeps its last date when its end is in UTC (#{kind})" do
      host = external_calendar_host(timezone: "America/New_York")
      [last, after_it] = for weeks <- 1..2, do: Date.add(host.date, 7 * weeks)

      connect_calendar(host, unquote(kind), """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:shift@example.com
      DTSTART:#{on(host.date)}T130000
      DURATION:PT30M
      RRULE:FREQ=WEEKLY;UNTIL=#{on(last)}T130000Z
      SUMMARY:Shift
      END:VEVENT
      END:VCALENDAR
      """)

      assert taken(host, host.date) == ["1:00 PM"]
      assert taken(host, last) == ["1:00 PM"]
      assert taken(host, after_it) == []
      assert {:error, :slot_taken} = book_slot(host, last, "1:00 PM")
    end

    test "an event written to end before it starts still takes an hour (#{kind})" do
      host = external_calendar_host(timezone: "America/New_York")

      connect_calendar(host, unquote(kind), """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:clinic@example.com
      DTSTART;TZID=America/New_York:#{on(host.date)}T120000
      DTEND;TZID=America/New_York:#{on(host.date)}T113000
      SUMMARY:Clinic
      END:VEVENT
      BEGIN:VEVENT
      UID:shift@example.com
      DTSTART:#{on(host.date)}T150000
      DTEND:#{on(host.date)}T153000Z
      SUMMARY:Shift
      END:VEVENT
      END:VCALENDAR
      """)

      # An hour each, and the host's buffer after it.
      assert taken(host, host.date) == ["12:00 PM", "1:00 PM", "3:00 PM", "4:00 PM"]
      assert "1:30 PM" in offered_slots(host, host.date)

      assert {:error, :slot_taken} = book_slot(host, host.date, "12:00 PM")
      assert {:error, :slot_taken} = book_slot(host, host.date, "3:00 PM")
    end

    test "an all-day event ending on the day it starts takes that day (#{kind})" do
      host = external_calendar_host(timezone: "Europe/Berlin")

      connect_calendar(host, unquote(kind), """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:leave@example.com
      DTSTART;VALUE=DATE:#{on(host.date)}
      DTEND;VALUE=DATE:#{on(host.date)}
      SUMMARY:Leave
      END:VEVENT
      BEGIN:VEVENT
      UID:weekly-leave@example.com
      DTSTART;VALUE=DATE:#{on(Date.add(host.date, 7))}
      DTEND;VALUE=DATE:#{on(Date.add(host.date, 7))}
      RRULE:FREQ=WEEKLY;COUNT=2
      SUMMARY:Weekly leave
      END:VEVENT
      END:VCALENDAR
      """)

      assert offered_slots(host, host.date) == []
      assert offered_slots(host, Date.add(host.date, 7)) == []
      assert offered_slots(host, Date.add(host.date, 14)) == []
      assert offered_slots(host, Date.add(host.date, 21)) != []

      assert {:error, :slot_taken} = book_slot(host, host.date, "1:00 PM")
      assert {:ok, _meeting} = book_slot(host, Date.add(host.date, 21), "1:00 PM")
    end

    test "an event that names no zone follows a host who changes their timezone (#{kind})" do
      host = external_calendar_host(timezone: "Europe/Berlin")

      integration =
        connect_calendar(host, unquote(kind), """
        BEGIN:VCALENDAR
        VERSION:2.0
        BEGIN:VEVENT
        UID:shift@example.com
        DTSTART:#{on(host.date)}T130000
        DURATION:PT30M
        SUMMARY:Shift
        END:VEVENT
        END:VCALENDAR
        """)

      assert taken(host, host.date) == ["1:00 PM"]

      {:ok, profile} = Profiles.update_timezone(host.profile, "America/New_York")
      host = %{host | profile: profile}
      if unquote(kind) == :feed, do: assert(:ok = sync_feed(integration))

      assert taken(host, host.date) == ["1:00 PM"]
    end
  end

  describe "an event that names no zone, in a calendar that names its own" do
    test "takes the hour it shows on the feed's clock" do
      host = external_calendar_host(timezone: "Europe/Berlin")
      connect_calendar(host, :feed, calendar_in("America/New_York", host.date))

      assert taken(host, host.date) == ["1:00 PM"]
      assert {:error, :slot_taken} = book_slot(host, host.date, "1:00 PM")
    end

    test "takes the hour it shows on the host's clock when the feed's zone is unknown" do
      host = external_calendar_host(timezone: "America/New_York")
      connect_calendar(host, :feed, calendar_in("Atlantis/Capital", host.date, "130000"))

      assert taken(host, host.date) == ["1:00 PM"]
    end

    # CalDAV serves each event as a document of its own, and no client writes
    # the zone of the calendar into it.
    test "takes the hour it shows on the host's clock in a CalDAV calendar" do
      host = external_calendar_host(timezone: "Europe/Berlin")

      connect_calendar(
        host,
        :caldav,
        calendar_in("America/New_York", host.date, "130000")
      )

      assert taken(host, host.date) == ["1:00 PM"]
    end
  end

  # 07:00 in New York is 13:00 in Berlin all but two weeks of the year; those
  # are passed over by asking for the wall clock 13:00 in Berlin shows there.
  defp calendar_in(zone, date, time \\ nil) do
    time =
      time ||
        date
        |> DateTime.new!(~T[13:00:00], "Europe/Berlin")
        |> DateTime.shift_zone!(zone)
        |> Calendar.strftime("%H%M%S")

    """
    BEGIN:VCALENDAR
    VERSION:2.0
    X-WR-TIMEZONE:#{zone}
    BEGIN:VEVENT
    UID:shift@example.com
    DTSTART:#{on(date)}T#{time}
    DURATION:PT30M
    SUMMARY:Shift
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp on(date), do: Date.to_iso8601(date, :basic)

  # The hours of the host's day, on the hour, that a visitor is not offered.
  defp taken(host, date) do
    slots = offered_slots(host, date)
    assert slots != []

    Enum.reject(
      ["11:00 AM", "12:00 PM", "1:00 PM", "2:00 PM", "3:00 PM", "4:00 PM"],
      &(&1 in slots)
    )
  end
end
