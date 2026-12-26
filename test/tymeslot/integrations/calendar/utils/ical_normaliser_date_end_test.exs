defmodule Tymeslot.Integrations.Calendar.ICalNormaliserDateEndTest do
  @moduledoc """
  An event with a start time whose end is a date alone, as the event cache and
  the live busy-time check read it: it ends at midnight in its own zone, and so
  does each date of one that repeats.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar

  import ExUnit.CaptureLog

  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Test.ICalSeriesFixtures

  @range {~U[2026-01-01 00:00:00Z], ~U[2027-01-01 00:00:00Z]}

  defp single(zone, start, end_date), do: document(zone, start, end_date, "")

  defp series(zone, start, end_date),
    do: document(zone, start, end_date, "RRULE:FREQ=WEEKLY;COUNT=2\n")

  defp document(zone, start, end_date, rule) do
    ICalSeriesFixtures.calendar("""
    #{ICalSeriesFixtures.custom_vtimezone()}BEGIN:VEVENT
    UID:shift@example.com
    DTSTART;TZID=#{zone}:#{start}
    DTEND;VALUE=DATE:#{end_date}
    #{rule}SUMMARY:Shift
    END:VEVENT
    """)
  end

  for {name, zone, first, second} <- [
        {"east of UTC", "Pacific/Auckland", ~U[2026-09-14 21:00:00Z], ~U[2026-09-21 21:00:00Z]},
        {"west of UTC", "America/New_York", ~U[2026-09-15 13:00:00Z], ~U[2026-09-22 13:00:00Z]},
        {"known to its calendar alone", "Customized Time Zone", ~U[2026-09-15 07:00:00Z],
         ~U[2026-09-22 07:00:00Z]}
      ] do
    test "takes an hour when the date is the day it starts, #{name}" do
      hours =
        for at <- unquote(Macro.escape([first, second])), do: {at, DateTime.add(at, 1, :hour)}

      ics = series(unquote(zone), "20260915T090000", "20260915")
      assert cached(ics) == hours
      assert live(ics) == hours

      ics = single(unquote(zone), "20260915T090000", "20260915")
      assert cached(ics) == Enum.take(hours, 1)
      assert live(ics) == Enum.take(hours, 1)
    end
  end

  test "is reported as kept with a default length when it ends before it starts" do
    ics = single("Pacific/Auckland", "20260915T090000", "20260915")
    log = capture_log(fn -> cached(ics) end)
    assert log =~ "Calendar event kept with a default duration"

    ics = single("Pacific/Auckland", "20260915T090000", "20260916")
    refute capture_log(fn -> cached(ics) end) =~ "default duration"
  end

  defp cached(ics) do
    {:ok, raw_events} = ICalParser.parse(ics)

    context = %{
      calendar_integration_id: 1,
      provider_calendar_id: "work",
      synced_at: ~U[2026-01-01 00:00:00Z],
      expansion_range: @range
    }

    {:ok, events} = ICalNormaliser.normalise_events(raw_events, context, :caldav)
    Enum.map(events, &{&1.start_at, &1.end_at})
  end

  defp live(ics) do
    {:ok, raw_events} = ICalParser.parse(ics)
    {from, to} = @range
    {:ok, occurrences} = ICalNormaliser.expand_occurrences(raw_events, from, to)
    Enum.map(occurrences, &{&1.start_time, &1.end_time})
  end

  for {name, zone, start, end_date, expected} <- [
        {"west of UTC", "America/New_York", "20261019T150000", "20261020",
         [
           {~U[2026-10-19 19:00:00Z], ~U[2026-10-20 04:00:00Z]},
           {~U[2026-10-26 19:00:00Z], ~U[2026-10-27 04:00:00Z]}
         ]},
        {"west of UTC, with a start later than midnight there", "America/New_York",
         "20261019T210000", "20261020",
         [
           {~U[2026-10-20 01:00:00Z], ~U[2026-10-20 04:00:00Z]},
           {~U[2026-10-27 01:00:00Z], ~U[2026-10-27 04:00:00Z]}
         ]},
        {"east of UTC", "Europe/Berlin", "20260914T150000", "20260915",
         [
           {~U[2026-09-14 13:00:00Z], ~U[2026-09-14 22:00:00Z]},
           {~U[2026-09-21 13:00:00Z], ~U[2026-09-21 22:00:00Z]}
         ]},
        # The clocks in Cairo go from 00:00 to 01:00 on 24 April 2026.
        {"at a midnight the clocks skip", "Africa/Cairo", "20260423T150000", "20260424",
         [
           {~U[2026-04-23 13:00:00Z], ~U[2026-04-23 22:00:00Z]},
           {~U[2026-04-30 12:00:00Z], ~U[2026-04-30 21:00:00Z]}
         ]},
        {"known to its calendar alone", "Customized Time Zone", "20260914T150000", "20260915",
         [
           {~U[2026-09-14 13:00:00Z], ~U[2026-09-14 22:00:00Z]},
           {~U[2026-09-21 13:00:00Z], ~U[2026-09-21 22:00:00Z]}
         ]}
      ] do
    test "ends at midnight in its own zone, #{name}" do
      ics = series(unquote(zone), unquote(start), unquote(end_date))
      [first | _later] = expected = unquote(Macro.escape(expected))

      assert cached(ics) == expected
      assert live(ics) == expected

      ics = single(unquote(zone), unquote(start), unquote(end_date))
      assert cached(ics) == [first]
      assert live(ics) == [first]
    end
  end
end
