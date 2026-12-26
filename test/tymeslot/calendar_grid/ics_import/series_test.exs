defmodule Tymeslot.CalendarGrid.IcsImport.SeriesTest do
  @moduledoc """
  Covers how an `.ics` import carries a recurring series across: which
  occurrences it excludes, and how an override moving one occurrence, or
  that occurrence and every later one, changes what is written. Read through
  `IcsImport.plan/2`, the only way in.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.CalendarGrid.IcsImport
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Properties

  defp ics(vevents) do
    Enum.join(
      ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Test//EN"] ++ vevents ++ ["END:VCALENDAR"],
      "\r\n"
    )
  end

  defp vevent(lines), do: Enum.join(["BEGIN:VEVENT"] ++ lines ++ ["END:VEVENT"], "\r\n")

  defp timed(uid, summary, start, finish, extra) do
    vevent(["UID:#{uid}", "SUMMARY:#{summary}", "DTSTART:#{start}", "DTEND:#{finish}"] ++ extra)
  end

  # An override moving the occurrence on `date` at 09:00 UTC, and every one
  # after it, to 14:00.
  defp later_from(date) do
    vevent([
      "UID:s@x",
      "SUMMARY:Standup, later",
      "RECURRENCE-ID;RANGE=THISANDFUTURE:#{date}T090000Z",
      "DTSTART:#{date}T140000Z",
      "DTEND:#{date}T141500Z"
    ])
  end

  defp plan!(content) do
    {:ok, plan} = IcsImport.plan(content)
    plan
  end

  describe "plan/2" do
    test "excludes a series' EXDATEs and moved occurrences, writing each move on its own" do
      plan =
        plan!(
          ics([
            timed("weekly@x", "Standup", "20261102T090000Z", "20261102T091500Z", [
              "RRULE:FREQ=WEEKLY;COUNT=10",
              "EXDATE:20261109T090000Z"
            ]),
            # The 16 November occurrence moved an hour later.
            timed("weekly@x", "Standup (late)", "20261116T100000Z", "20261116T101500Z", [
              "RECURRENCE-ID:20261116T090000Z"
            ]),
            # The 23 November occurrence was cancelled.
            timed("weekly@x", "Standup", "20261123T090000Z", "20261123T091500Z", [
              "RECURRENCE-ID:20261123T090000Z",
              "STATUS:CANCELLED"
            ])
          ])
        )

      assert [series, moved] = plan.events
      assert series.recurrence_rule =~ "FREQ=WEEKLY"

      assert Enum.sort(series.recurrence_exceptions, DateTime) == [
               ~U[2026-11-09 09:00:00Z],
               ~U[2026-11-16 09:00:00Z],
               ~U[2026-11-23 09:00:00Z]
             ]

      assert moved.summary == "Standup (late)"
      assert moved.start_time == ~U[2026-11-16 10:00:00Z]
      refute Map.has_key?(moved, :recurrence_rule)
      assert plan.series == 1
    end

    test "reads a wall-clock RECURRENCE-ID in the series' own zone" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:berlin@x",
              "SUMMARY:Yoga",
              "DTSTART;TZID=Europe/Berlin:20260706T180000",
              "DTEND;TZID=Europe/Berlin:20260706T190000",
              "RRULE:FREQ=WEEKLY;COUNT=4"
            ]),
            vevent([
              "UID:berlin@x",
              "SUMMARY:Yoga",
              "RECURRENCE-ID;TZID=Europe/Berlin:20260713T180000",
              "DTSTART;TZID=Europe/Berlin:20260713T190000",
              "DTEND;TZID=Europe/Berlin:20260713T200000"
            ])
          ])
        )

      assert [series, _moved] = plan.events
      # 18:00 in Berlin summer time is 16:00 UTC.
      assert series.recurrence_exceptions == [~U[2026-07-13 16:00:00Z]]
    end

    test "writes an all-day series' timed exclusions as the dates they fall on" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:d@x",
              "SUMMARY:Daily",
              "DTSTART;VALUE=DATE:20261005",
              "DTEND;VALUE=DATE:20261006",
              "RRULE:FREQ=DAILY;COUNT=5",
              "EXDATE:20261007T000000Z"
            ]),
            vevent([
              "UID:d@x",
              "SUMMARY:Daily, moved",
              "RECURRENCE-ID:20261008T000000Z",
              "DTSTART;VALUE=DATE:20261010",
              "DTEND;VALUE=DATE:20261011"
            ])
          ])
        )

      series = Enum.find(plan.events, &Map.has_key?(&1, :recurrence_rule))
      assert Enum.sort(series.recurrence_exceptions, Date) == [~D[2026-10-07], ~D[2026-10-08]]
      assert Properties.build_exdate(series) == "EXDATE;VALUE=DATE:20261007,20261008"
    end

    test "takes an all-day date named by its midnight in the calendar's zone as that date" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:d@x",
              "SUMMARY:Daily",
              "DTSTART;VALUE=DATE:20261005",
              "DTEND;VALUE=DATE:20261006",
              "RRULE:FREQ=DAILY;COUNT=5"
            ]),
            vevent([
              "UID:d@x",
              "SUMMARY:Daily, moved",
              "RECURRENCE-ID;TZID=Europe/Berlin:20261007T000000",
              "DTSTART;VALUE=DATE:20261010",
              "DTEND;VALUE=DATE:20261011"
            ])
          ])
        )

      series = Enum.find(plan.events, &Map.has_key?(&1, :recurrence_rule))
      assert Properties.build_exdate(series) == "EXDATE;VALUE=DATE:20261007"
    end

    test "excludes an occurrence named in a zone only the file's VTIMEZONE defines" do
      vtimezone =
        Enum.join(
          [
            "BEGIN:VTIMEZONE",
            "TZID:Customized Time Zone",
            "BEGIN:STANDARD",
            "DTSTART:16010101T000000",
            "TZOFFSETFROM:+0200",
            "TZOFFSETTO:+0200",
            "END:STANDARD",
            "END:VTIMEZONE"
          ],
          "\r\n"
        )

      plan =
        plan!(
          ics([
            vtimezone,
            vevent([
              "UID:c@x",
              "SUMMARY:Series",
              "DTSTART;TZID=Customized Time Zone:20261102T100000",
              "DTEND;TZID=Customized Time Zone:20261102T110000",
              "RRULE:FREQ=DAILY;COUNT=3"
            ]),
            vevent([
              "UID:c@x",
              "SUMMARY:Moved",
              "RECURRENCE-ID;TZID=Customized Time Zone:20261103T100000",
              "DTSTART;TZID=Customized Time Zone:20261103T150000",
              "DTEND;TZID=Customized Time Zone:20261103T160000"
            ])
          ])
        )

      assert [series, moved] = plan.events
      assert series.recurrence_exceptions == [~U[2026-11-03 08:00:00Z]]
      assert moved.start_time == ~U[2026-11-03 13:00:00Z]
    end

    test "excludes an occurrence whose wall clock a DST change repeats, at its first instant" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:dst@x",
              "SUMMARY:Night shift",
              "DTSTART;TZID=Europe/Berlin:20261024T023000",
              "DTEND;TZID=Europe/Berlin:20261024T033000",
              "RRULE:FREQ=DAILY;COUNT=3"
            ]),
            vevent([
              "UID:dst@x",
              "SUMMARY:Night shift, moved",
              "RECURRENCE-ID:20261025T023000",
              "DTSTART;TZID=Europe/Berlin:20261025T050000",
              "DTEND;TZID=Europe/Berlin:20261025T060000"
            ])
          ])
        )

      series = Enum.find(plan.events, &Map.has_key?(&1, :recurrence_rule))
      assert series.recurrence_exceptions == [~U[2026-10-25 00:30:00Z]]
    end

    test "splits a series where an override changes that occurrence and every later one" do
      plan =
        plan!(
          ics([
            timed("s@x", "Standup", "20261102T090000Z", "20261102T091500Z", [
              "RRULE:FREQ=DAILY;COUNT=5",
              "EXDATE:20261105T090000Z"
            ]),
            vevent([
              "UID:s@x",
              "SUMMARY:Standup, later",
              "RECURRENCE-ID;RANGE=THISANDFUTURE:20261104T090000Z",
              "DTSTART:20261104T140000Z",
              "DTEND:20261104T141500Z"
            ])
          ])
        )

      assert [head, tail] = plan.events
      assert head.summary == "Standup"
      assert head.recurrence_rule == "FREQ=DAILY;UNTIL=20261104T085959Z"
      refute Map.has_key?(head, :recurrence_exceptions)

      assert tail.summary == "Standup, later"
      assert tail.start_time == ~U[2026-11-04 14:00:00Z]
      assert tail.recurrence_rule == "FREQ=DAILY;COUNT=3"
      assert tail.recurrence_exceptions == [~U[2026-11-05 14:00:00Z]]
      assert plan.series == 2
    end

    test "counts a start off the rule as the first occurrence when splitting" do
      # Monday and Wednesday from Tuesday 3 November: the Tuesday counts
      # (RFC 5545 3.3.10), so 3, 4 and 9 November come before the 11th.
      plan =
        plan!(
          ics([
            timed("s@x", "Standup", "20261103T090000Z", "20261103T091500Z", [
              "RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=8"
            ]),
            later_from("20261111")
          ])
        )

      assert [head, tail] = plan.events
      assert head.recurrence_rule == "FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20261111T085959Z"
      assert tail.recurrence_rule == "FREQ=WEEKLY;BYDAY=MO,WE;COUNT=5"
    end

    test "leaves an off-rule start alone in the head when splitting at the rule's first date" do
      plan =
        plan!(
          ics([
            timed("s@x", "Standup", "20261103T090000Z", "20261103T091500Z", [
              "RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=8"
            ]),
            later_from("20261104")
          ])
        )

      assert [head, tail] = plan.events
      assert head.recurrence_rule == "FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20261104T085959Z"
      assert tail.recurrence_rule == "FREQ=WEEKLY;BYDAY=MO,WE;COUNT=7"
    end

    test "ends a series where an override cancels that occurrence and every later one" do
      plan =
        plan!(
          ics([
            timed("s@x", "Standup", "20261102T090000Z", "20261102T091500Z", [
              "RRULE:FREQ=DAILY;COUNT=5"
            ]),
            vevent([
              "UID:s@x",
              "STATUS:CANCELLED",
              "RECURRENCE-ID;RANGE=THISANDFUTURE:20261104T090000Z",
              "DTSTART:20261104T090000Z",
              "DTEND:20261104T091500Z"
            ])
          ])
        )

      assert [%{recurrence_rule: "FREQ=DAILY;UNTIL=20261104T085959Z"}] = plan.events
    end

    test "replaces the whole series when the change starts at its first occurrence" do
      plan =
        plan!(
          ics([
            timed("s@x", "Standup", "20261102T090000Z", "20261102T091500Z", [
              "RRULE:FREQ=DAILY;COUNT=5"
            ]),
            vevent([
              "UID:s@x",
              "SUMMARY:Standup, later",
              "RECURRENCE-ID;RANGE=THISANDFUTURE:20261102T090000Z",
              "DTSTART:20261102T140000Z",
              "DTEND:20261102T141500Z"
            ])
          ])
        )

      assert [%{summary: "Standup, later", recurrence_rule: "FREQ=DAILY;COUNT=5"}] = plan.events
    end
  end

  describe "plan/2 on an event that lists dates" do
    # The starts of what is written, by title, the series apart.
    defp starts(plan) do
      singles = Enum.reject(plan.events, &Map.has_key?(&1, :recurrence_rule))
      Enum.map(singles, &{&1.summary, &1.start_time})
    end

    test "writes each date as an event of its own, less those excluded or changed" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:shift@x",
              "SUMMARY:Shift",
              "DTSTART;TZID=Europe/Berlin:20261019T080000",
              "DTEND;TZID=Europe/Berlin:20261019T160000",
              "RDATE;TZID=Europe/Berlin:20261020T080000,20261102T100000,20261103T080000",
              "RDATE;TZID=Europe/Berlin:20261104T080000,20261104T200000",
              "RDATE;TZID=Europe/Berlin:20261106T003000",
              "EXDATE;TZID=Europe/Berlin:20261020T080000",
              "EXDATE;VALUE=DATE:20261104,20261106"
            ]),
            vevent([
              "UID:shift@x",
              "SUMMARY:Late shift",
              "RECURRENCE-ID;TZID=Europe/Berlin:20261103T080000",
              "DTSTART;TZID=Europe/Berlin:20261103T140000",
              "DTEND;TZID=Europe/Berlin:20261103T220000"
            ])
          ])
        )

      # Berlin leaves summer time on 25 October.
      assert starts(plan) == [
               {"Shift", ~U[2026-10-19 06:00:00Z]},
               {"Shift", ~U[2026-11-02 09:00:00Z]},
               {"Late shift", ~U[2026-11-03 13:00:00Z]}
             ]

      assert Enum.map(plan.events, &DateTime.diff(&1.end_time, &1.start_time, :hour)) == [8, 8, 8]
      assert Enum.all?(plan.events, &(&1.timezone == "Europe/Berlin"))
      refute Enum.any?(plan.events, &Map.has_key?(&1, :recurrence_exceptions))
      assert plan.series == 0
    end

    test "writes a change of the first date in its place, not beside it" do
      plan =
        plan!(
          ics([
            timed("a@x", "Shift", "20261102T080000Z", "20261102T090000Z", [
              "RDATE:20261105T080000Z"
            ]),
            timed("a@x", "Moved", "20261102T120000Z", "20261102T130000Z", [
              "RECURRENCE-ID:20261102T080000Z"
            ])
          ])
        )

      assert starts(plan) == [
               {"Shift", ~U[2026-11-05 08:00:00Z]},
               {"Moved", ~U[2026-11-02 12:00:00Z]}
             ]
    end

    test "writes an all-day event on each day" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:off@x",
              "SUMMARY:Office closed",
              "DTSTART;VALUE=DATE:20261224",
              "DTEND;VALUE=DATE:20261226",
              "RDATE;VALUE=DATE:20270401,20270501",
              "EXDATE;VALUE=DATE:20270401"
            ])
          ])
        )

      assert Enum.map(plan.events, &{&1.start_time, &1.end_time, &1.all_day}) == [
               {~D[2026-12-24], ~D[2026-12-26], true},
               {~D[2027-05-01], ~D[2027-05-03], true}
             ]
    end

    test "writes those beside a rule that the rule does not make" do
      for {rule, extra} <- [
            {"FREQ=WEEKLY", []},
            {"FREQ=WEEKLY;COUNT=3", [{"Standup", ~U[2026-11-23 09:00:00Z]}]},
            {"FREQ=WEEKLY;UNTIL=20261117T000000Z", [{"Standup", ~U[2026-11-23 09:00:00Z]}]}
          ] do
        plan =
          plan!(
            ics([
              timed("s@x", "Standup", "20261102T090000Z", "20261102T091500Z", [
                "RRULE:#{rule}",
                "RDATE:20261102T090000Z,20261109T090000Z,20261112T090000Z,20261123T090000Z",
                "RDATE:20261113T090000Z",
                "EXDATE:20261113T090000Z"
              ])
            ])
          )

        assert [%{recurrence_rule: ^rule} = series | _dates] = plan.events
        assert series.start_time == ~U[2026-11-02 09:00:00Z]
        assert series.recurrence_exceptions == [~U[2026-11-13 09:00:00Z]]
        assert starts(plan) == [{"Standup", ~U[2026-11-12 09:00:00Z]} | extra]
        assert plan.series == 1
      end
    end

    test "writes one listed beside a rule it cannot follow" do
      plan =
        plan!(
          ics([
            timed("s@x", "Check", "20261102T090000Z", "20261102T091500Z", [
              "RRULE:FREQ=DAILY;BYYEARDAY=306",
              "RDATE:20261112T090000Z"
            ])
          ])
        )

      assert [%{recurrence_rule: _rule}, _date] = plan.events
      assert starts(plan) == [{"Check", ~U[2026-11-12 09:00:00Z]}]
    end

    test "moves the later ones where a change takes in every later date" do
      rdates = ["RDATE:20261103T120000Z,20261105T120000Z,20261106T090000Z"]

      for {rule, earlier, later} <- [
            {[], [{"Standup", ~U[2026-11-02 09:00:00Z]}], ~U[2026-11-04 14:00:00Z]},
            {["RRULE:FREQ=DAILY;COUNT=5"], [], nil}
          ] do
        plan =
          plan!(
            ics([
              timed("s@x", "Standup", "20261102T090000Z", "20261102T091500Z", rule ++ rdates),
              later_from("20261104")
            ])
          )

        expected =
          earlier ++
            [{"Standup", ~U[2026-11-03 12:00:00Z]}] ++
            if(later, do: [{"Standup, later", later}], else: []) ++
            [{"Standup, later", ~U[2026-11-05 17:00:00Z]}] ++
            if(later, do: [{"Standup, later", ~U[2026-11-06 14:00:00Z]}], else: [])

        assert starts(plan) == expected
      end
    end

    test "moves one alone where the change of every later date starts on it, beside a rule" do
      plan =
        plan!(
          ics([
            timed("s@x", "Standup", "20261102T090000Z", "20261102T091500Z", [
              "RRULE:FREQ=WEEKLY",
              "RDATE:20261104T090000Z,20261105T090000Z"
            ]),
            later_from("20261104")
          ])
        )

      assert [%{recurrence_rule: "FREQ=WEEKLY"} | _dates] = plan.events

      assert starts(plan) == [
               {"Standup", ~U[2026-11-05 09:00:00Z]},
               {"Standup, later", ~U[2026-11-04 14:00:00Z]}
             ]
    end

    test "counts and narrows them one by one" do
      dates = for n <- 1..1_200, do: ~D[2026-01-01] |> Date.add(n) |> Date.to_iso8601(:basic)

      file =
        ics([
          vevent([
            "UID:d@x",
            "SUMMARY:Shift",
            "DTSTART;VALUE=DATE:20260101",
            "RDATE;VALUE=DATE:#{Enum.join(dates, ",")}"
          ])
        ])

      assert {:error, {:too_many_events, %{events: 1_201}}} = IcsImport.plan(file)

      assert {:ok, plan} = IcsImport.plan(file, "Etc/UTC", from: ~D[2026-12-31])
      assert plan.left_out == 364
      assert length(plan.events) == 837
    end
  end
end
