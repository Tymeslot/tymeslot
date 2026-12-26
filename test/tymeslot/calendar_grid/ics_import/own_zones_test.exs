defmodule Tymeslot.CalendarGrid.IcsImport.OwnZonesTest do
  @moduledoc """
  Importing events in a time zone only their `.ics` file defines: a series keeps
  its time of day in the calendar it is written to, or is left out.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar

  alias Tymeslot.CalendarGrid.IcsImport
  alias Tymeslot.Test.ICalSeriesFixtures

  @zone "TZID=Customized Time Zone"

  # A quarter of an hour ahead of Berlin, with its changes: no known clock.
  defp no_known_clock do
    ICalSeriesFixtures.custom_vtimezone()
    |> String.replace("+0100", "+0115")
    |> String.replace("+0200", "+0215")
  end

  defp plan(vtimezone, events, zone) do
    body =
      Enum.map_join(events, &(Enum.join(["BEGIN:VEVENT" | &1] ++ ["END:VEVENT"], "\n") <> "\n"))

    IcsImport.plan(ICalSeriesFixtures.calendar(vtimezone <> body), zone)
  end

  defp event(uid, lines \\ []),
    do: [
      "UID:#{uid}",
      "SUMMARY:#{uid}",
      "DTSTART;#{@zone}:20260608T003000",
      "DURATION:PT1H" | lines
    ]

  test "a series is written in the user's own zone when its clock is the same" do
    series = event("series", ["RRULE:FREQ=WEEKLY;BYDAY=MO", "EXDATE;#{@zone}:20261207T003000"])

    assert {:ok, %{events: [event], unreadable: 0}} =
             plan(ICalSeriesFixtures.custom_vtimezone(), [series], "Europe/Paris")

    assert event.timezone == "Europe/Paris"
    assert event.series_timezone == "Europe/Paris"
    assert event.start_time == ~U[2026-06-07 22:30:00Z]
    assert event.recurrence_exceptions == [~U[2026-12-06 23:30:00Z]]
  end

  test "a series is written in another zone with the same clock when the user's differs" do
    series = event("series", ["RRULE:FREQ=WEEKLY"])

    assert {:ok, %{events: [event]}} =
             plan(ICalSeriesFixtures.custom_vtimezone(), [series], "America/New_York")

    for {at, hour} <- [{~U[2027-01-15 12:00:00Z], 13}, {~U[2027-07-15 12:00:00Z], 14}],
        do: assert(DateTime.shift_zone!(at, event.timezone).hour == hour)
  end

  test "a series in a zone with no such clock is left out, and other events are kept" do
    events = [
      event("series", ["RRULE:FREQ=WEEKLY"]),
      event("single"),
      event("listed", ["RDATE;#{@zone}:20261207T003000"]),
      event("days", ["RDATE;VALUE=DATE:20261207"])
    ]

    assert {:ok, plan} = plan(no_known_clock(), events, "Europe/Berlin")

    assert plan.unreadable == 2

    assert Enum.map(plan.events, &{&1.summary, &1.start_time, &1.timezone}) == [
             {"single", ~U[2026-06-07 22:15:00Z], "Etc/UTC"},
             {"listed", ~U[2026-06-07 22:15:00Z], "Etc/UTC"},
             {"listed", ~U[2026-12-06 23:15:00Z], "Etc/UTC"}
           ]
  end

  # Fixed clocks hours away from UTC, so the end's date is not the UTC one.
  test "an event ending on a date ends as that day starts in the file's own zone" do
    zones =
      for {name, offset} <- [{"West", "-0737"}, {"East", "+0737"}], into: "" do
        """
        BEGIN:VTIMEZONE
        TZID:#{name}
        BEGIN:STANDARD
        DTSTART:16010101T000000
        TZOFFSETFROM:#{offset}
        TZOFFSETTO:#{offset}
        END:STANDARD
        END:VTIMEZONE
        """
      end

    events =
      for {uid, zone, date} <- [
            {"west", "West", "20261006"},
            {"east", "East", "20261006"},
            {"same day", "West", "20261005"}
          ] do
        [
          "UID:#{uid}",
          "SUMMARY:#{uid}",
          "DTSTART;TZID=#{zone}:20261005T180000",
          "DTEND;VALUE=DATE:#{date}"
        ]
      end

    assert {:ok, plan} = plan(zones, events, "Etc/UTC")

    assert Enum.map(plan.events, &{&1.summary, &1.start_time, &1.end_time}) == [
             {"west", ~U[2026-10-06 01:37:00Z], ~U[2026-10-06 07:37:00Z]},
             {"east", ~U[2026-10-05 10:23:00Z], ~U[2026-10-05 16:23:00Z]},
             {"same day", ~U[2026-10-06 01:37:00Z], ~U[2026-10-06 02:37:00Z]}
           ]
  end

  test "an event in a zone that cannot be read is left out" do
    unreadable =
      String.replace(ICalSeriesFixtures.custom_vtimezone(), "BYMONTH=3;BYDAY=-1SU", "BYWEEKNO=13")

    assert plan(unreadable, [event("single")], "Europe/Berlin") == {:error, :unreadable_events}
  end
end
