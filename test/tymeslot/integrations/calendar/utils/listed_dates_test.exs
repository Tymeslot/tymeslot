defmodule Tymeslot.Integrations.Calendar.ListedDatesTest do
  @moduledoc """
  Events that repeat on the dates they list (`RDATE`), with a repeat rule or
  without one, as the live availability read and the sync expand them.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :capture_log

  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @range {~U[2026-11-01 00:00:00Z], ~U[2026-12-01 00:00:00Z]}

  defp parse(vevents) do
    body = Enum.map(vevents, &["BEGIN:VEVENT\n", Enum.intersperse(&1, "\n"), "\nEND:VEVENT\n"])

    {:ok, raw} =
      ICalParser.parse(
        IO.iodata_to_binary(["BEGIN:VCALENDAR\nVERSION:2.0\n", body, "END:VCALENDAR\n"])
      )

    raw
  end

  # The starts the live read makes, checked to be those the sync caches.
  defp starts(vevents) do
    raw = parse(vevents)
    {range_start, range_end} = @range
    {:ok, live} = ICalNormaliser.expand_occurrences(raw, range_start, range_end)
    live = live |> Enum.map(& &1.start_time) |> Enum.sort_by(&to_string/1)

    cached = raw |> cached() |> Enum.map(&(&1.start_date || &1.start_at))
    assert Enum.sort_by(cached, &to_string/1) == live
    live
  end

  defp cached(raw) do
    context = %{
      calendar_integration_id: 1,
      provider_calendar_id: "/cal/",
      synced_at: ~U[2026-11-01 00:00:00Z],
      expansion_range: @range
    }

    {:ok, events} = ICalNormaliser.normalise_events(raw, context, :caldav)
    events
  end

  defp timed(lines),
    do:
      ["UID:shift", "DTSTART:20261103T140000Z", "DTEND:20261103T150000Z", "SUMMARY:Shift"] ++
        lines

  test "an event without a rule takes place at its start and on every date it lists" do
    assert starts([
             timed(["RDATE:20261105T140000Z,20261110T090000Z", "RDATE:20270105T140000Z"])
           ]) == [~U[2026-11-03 14:00:00Z], ~U[2026-11-05 14:00:00Z], ~U[2026-11-10 09:00:00Z]]
  end

  test "each date is stored as a part of the series, without a rule" do
    events = cached(parse([timed(["RDATE:20261105T140000Z"])]))

    assert Enum.map(events, & &1.uid) == ["shift_20261103T140000", "shift_20261105T140000"]
    assert Enum.map(events, & &1.recurrence_rule) == [nil, nil]
    assert Enum.map(events, & &1.end_at) == [~U[2026-11-03 15:00:00Z], ~U[2026-11-05 15:00:00Z]]
  end

  test "excluded dates are left out, the first among them" do
    assert starts([
             timed([
               "RDATE:20261105T140000Z,20261110T140000Z",
               "EXDATE:20261103T140000Z,20261110T140000Z"
             ])
           ]) == [~U[2026-11-05 14:00:00Z]]
  end

  test "a date changed on its own is where the change put it alone" do
    moved = [
      "UID:shift",
      "RECURRENCE-ID:20261105T140000Z",
      "DTSTART:20261106T080000Z",
      "DTEND:20261106T090000Z"
    ]

    assert starts([timed(["RDATE:20261105T140000Z"]), moved]) ==
             [~U[2026-11-03 14:00:00Z], ~U[2026-11-06 08:00:00Z]]
  end

  test "a date listed in UTC is one of the series' own zone" do
    zoned = [
      "UID:shift",
      "DTSTART;TZID=Europe/Berlin:20261103T140000",
      "DTEND;TZID=Europe/Berlin:20261103T150000",
      "RDATE:20261105T130000Z,20261110T130000Z"
    ]

    changed = [
      "UID:shift",
      "RECURRENCE-ID;TZID=Europe/Berlin:20261105T140000",
      "DTSTART;TZID=Europe/Berlin:20261105T180000",
      "DTEND;TZID=Europe/Berlin:20261105T190000"
    ]

    for rule <- [[], ["RRULE:FREQ=DAILY;COUNT=1"]] do
      assert starts([zoned ++ rule, changed]) ==
               [~U[2026-11-03 13:00:00Z], ~U[2026-11-05 17:00:00Z], ~U[2026-11-10 13:00:00Z]]
    end
  end

  test "a bare date on a timed event is that day at the event's time" do
    assert starts([timed(["RDATE;VALUE=DATE:20261105"])]) ==
             [~U[2026-11-03 14:00:00Z], ~U[2026-11-05 14:00:00Z]]
  end

  test "an all-day event takes place on each day it lists" do
    all_day = ["UID:leave", "DTSTART;VALUE=DATE:20261103", "DTEND;VALUE=DATE:20261104"]

    assert starts([all_day ++ ["RDATE;VALUE=DATE:20261105", "RDATE:20261110T000000Z"]]) ==
             [~D[2026-11-03], ~D[2026-11-05], ~D[2026-11-10]]
  end

  test "a date listed or excluded with a time names, for an all-day event, the day it is written with" do
    all_day = ["UID:leave", "DTSTART;VALUE=DATE:20261103", "DTEND;VALUE=DATE:20261104"]

    listed =
      all_day ++
        [
          "RDATE;TZID=Europe/Berlin:20261105T000000,20261110T000000",
          "RDATE;TZID=America/New_York:20261112T230000",
          "EXDATE;TZID=Europe/Berlin:20261110T000000"
        ]

    assert starts([listed]) == [~D[2026-11-03], ~D[2026-11-05], ~D[2026-11-12]]

    excluded =
      all_day ++ ["RRULE:FREQ=DAILY;COUNT=3", "EXDATE;TZID=Europe/Berlin:20261104T000000"]

    assert starts([excluded]) == [~D[2026-11-03], ~D[2026-11-05]]
  end

  test "several dates a day are all kept, beside a rule as well" do
    listed =
      for day <- 1..30, hour <- 8..17 do
        ~D[2026-11-01]
        |> Date.add(day - 1)
        |> DateTime.new!(Time.new!(hour, 30, 0))
        |> Calendar.strftime("%Y%m%dT%H%M%SZ")
      end

    rdates = "RDATE:" <> Enum.join(listed, ",")
    assert length(starts([timed([rdates])])) == 301
    assert length(starts([timed([rdates, "RRULE:FREQ=DAILY"])])) == 328
  end

  test "a rule that cannot be followed keeps the dates listed beside it" do
    assert starts([timed(["RRULE:FREQ=HOURLY;INTERVAL=4", "RDATE:20261105T140000Z"])]) ==
             [~U[2026-11-03 14:00:00Z], ~U[2026-11-05 14:00:00Z]]
  end

  test "a period is read by its start" do
    assert starts([
             timed(["RDATE;VALUE=PERIOD:20261105T140000Z/PT3H,20261110T090000Z/20261110T100000Z"])
           ]) == [~U[2026-11-03 14:00:00Z], ~U[2026-11-05 14:00:00Z], ~U[2026-11-10 09:00:00Z]]
  end

  test "the parser says when a list was read only in part" do
    gap = fn lines -> [timed(lines)] |> parse() |> hd() |> Map.fetch!(:rdate_gap) end

    assert gap.(["RDATE:20261105T140000Z"]) == nil
    assert gap.(["RDATE;TZID=Europe/Berlin:20261105T140000"]) == nil
    assert gap.(["RDATE:20261105T140000Z,soon"]) == "unreadable RDATE"

    other_length = "RDATE periods given the event's own length"

    for period <- ["PT3H", "PT30M", "20261105T143000Z", "later", "-PT1H", ""] do
      assert gap.(["RDATE;VALUE=PERIOD:20261105T140000Z/#{period}"]) == other_length
    end

    assert gap.(["RDATE;VALUE=PERIOD:20261104T140000Z/PT1H,20261105T140000Z/PT3H"]) ==
             other_length
  end

  test "a period as long as the event is read in full" do
    gap = fn lines -> [lines] |> parse() |> hd() |> Map.fetch!(:rdate_gap) end

    for period <- [
          "20261105T140000Z/PT1H",
          "20261105T140000Z/PT60M",
          "20261105T140000Z/20261105T150000Z"
        ] do
      assert gap.(timed(["RDATE;VALUE=PERIOD:#{period}"])) == nil
    end

    zoned = [
      "UID:shift",
      "DTSTART;TZID=Europe/Berlin:20261103T140000",
      "DTEND;TZID=Europe/Berlin:20261103T150000"
    ]

    assert gap.(
             zoned ++ ["RDATE;VALUE=PERIOD;TZID=Europe/Berlin:20261105T140000/20261105T150000"]
           ) == nil

    assert gap.(zoned ++ ["RDATE;VALUE=PERIOD:20261105T130000Z/20261105T140000Z"]) == nil

    all_day = ["UID:leave", "DTSTART;VALUE=DATE:20261103", "DURATION:P1D"]
    assert gap.(all_day ++ ["RDATE;VALUE=PERIOD:20261105T000000Z/P1D"]) == nil
  end

  describe "a calendar made to be costly" do
    test "lists as many exclusions as dates" do
      first = ~U[2026-11-01 00:00:00Z]
      dates = for n <- 1..45_000, do: DateTime.add(first, n * 50, :second)
      event = %{start_time: first, end_time: DateTime.add(first, 60), recurrence_rule: nil}
      {range_start, range_end} = @range

      assert [%{start_time: ^first}, _last] =
               RecurrenceExpander.expand(event, range_start, range_end,
                 rdates: dates,
                 exdates: Enum.drop(dates, -1)
               )
    end

    # Every date is stored with the whole list.
    test "is refused when an event lists more dates than are stored at once" do
      {range_start, range_end} = @range

      read = fn count ->
        event = %{
          uid: "shift",
          start_time: range_start,
          end_time: DateTime.add(range_start, 60),
          rdates: for(n <- 1..count, do: DateTime.add(range_start, n * 300))
        }

        ICalNormaliser.expand_occurrences([event], range_start, range_end)
      end

      assert {:ok, occurrences} = read.(2_000)
      assert length(occurrences) == 2_001
      assert read.(8_000) == {:error, :response_too_large}
    end
  end
end
