defmodule Tymeslot.Integrations.Calendar.ICalBuilder.SeriesSplitTest do
  @moduledoc """
  Splitting a recurring event stored as one CalDAV resource in two at one of
  its occurrences, for an edit of it and every following one
  (`Series.split/5`).

  The head is the original resource ended before the slot, the tail a new
  one starting at it. The round trips at the bottom read both back through
  the sync's parser and normaliser, which is where a miscounted tail or a
  head that runs on shows: as occurrences the series never had, or shown
  twice.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]
  import Tymeslot.Test.ICalSeriesFixtures

  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @vtimezone vtimezone()

  # A weekly Berlin series of ten from Monday 5 January 2026 (winter,
  # UTC+1), with an occurrence excluded and one moved on each side of the
  # 26 January occurrence, the fourth, where it is split.
  @berlin_master """
  BEGIN:VEVENT
  UID:weekly-sync@example.com
  DTSTAMP:20260101T090000Z
  DTSTART;TZID=Europe/Berlin:20260105T100000
  DTEND;TZID=Europe/Berlin:20260105T103000
  RRULE:FREQ=WEEKLY;COUNT=10
  EXDATE;TZID=Europe/Berlin:20260112T100000,20260209T100000
  SUMMARY:Weekly sync
  ATTENDEE;PARTSTAT=ACCEPTED:mailto:ada@example.com
  X-EXAMPLE-FLAG:kept
  BEGIN:VALARM
  ACTION:DISPLAY
  TRIGGER:-PT10M
  END:VALARM
  END:VEVENT
  """

  defp berlin_override(date, summary) do
    """
    BEGIN:VEVENT
    UID:weekly-sync@example.com
    DTSTAMP:20260101T090000Z
    RECURRENCE-ID;TZID=Europe/Berlin:#{date}T100000
    DTSTART;TZID=Europe/Berlin:#{date}T150000
    DTEND;TZID=Europe/Berlin:#{date}T153000
    SUMMARY:#{summary}
    END:VEVENT
    """
  end

  @split_key "20260126T100000"

  defp berlin_document do
    calendar(
      @vtimezone <>
        @berlin_master <>
        berlin_override("20260119", "Earlier, moved") <>
        berlin_override("20260216", "Later, moved")
    )
  end

  defp split!(document, key, changes \\ %{}, timezone \\ nil) do
    assert {:ok, %{head: head, tail: tail, tail_uid: uid}} =
             Series.split(document, key, changes, timezone)

    {head, tail, uid}
  end

  defp master_of(document), do: document |> vevents() |> Enum.find(&(not recurrence_id?(&1)))
  defp overrides_of(document), do: document |> vevents() |> Enum.filter(&recurrence_id?/1)
  defp recurrence_id?(vevent), do: Enum.any?(vevent, &String.starts_with?(&1, "RECURRENCE-ID"))
  defp rrule_of(document), do: document |> master_of() |> Enum.find(&(&1 =~ ~r/^RRULE/))

  describe "split/5, the head" do
    test "a zoned series ends a second before the slot, as a UTC instant, its COUNT gone" do
      {head, _tail, _uid} = split!(berlin_document(), @split_key)

      # 26 January, 10:00 in Berlin (UTC+1), is 09:00 UTC.
      assert rrule_of(head) == "RRULE:FREQ=WEEKLY;UNTIL=20260126T085959Z"
    end

    test "a UTC series ends a second before the slot, in UTC" do
      document = calendar(master("DTSTART:20260105T090000Z"))
      {head, _tail, _uid} = split!(document, "20260126T090000")

      assert rrule_of(head) == "RRULE:FREQ=WEEKLY;UNTIL=20260126T085959Z"
    end

    test "an all-day series ends the day before the slot, as a date" do
      document = calendar(master("DTSTART;VALUE=DATE:20260105"))
      {head, _tail, _uid} = split!(document, "20260126")

      assert rrule_of(head) == "RRULE:FREQ=WEEKLY;UNTIL=20260125"
    end

    test "a floating series ends a second before the slot, as a floating wall clock" do
      document = calendar(master("DTSTART:20260105T100000"))
      {head, _tail, _uid} = split!(document, "20260126T100000")

      assert rrule_of(head) == "RRULE:FREQ=WEEKLY;UNTIL=20260126T095959"
    end

    test "keeps the exceptions and overrides before the slot and drops the rest" do
      {head, _tail, _uid} = split!(berlin_document(), @split_key)

      assert "EXDATE;TZID=Europe/Berlin:20260112T100000" in master_of(head)
      refute Enum.any?(lines(head), &(&1 =~ "20260209"))

      assert [override] = overrides_of(head)
      assert "RECURRENCE-ID;TZID=Europe/Berlin:20260119T100000" in override
      assert "UID:weekly-sync@example.com" in override
    end

    test "takes none of the edit" do
      {head, _tail, _uid} = split!(berlin_document(), @split_key, %{summary: "Renamed"})

      assert "SUMMARY:Weekly sync" in master_of(head)
      assert "DTSTART;TZID=Europe/Berlin:20260105T100000" in master_of(head)
    end
  end

  describe "split/5, the tail" do
    test "starts at the slot in the master's zone, under a new UID" do
      {_head, tail, uid} = split!(berlin_document(), @split_key)
      master = master_of(tail)

      assert uid != "weekly-sync@example.com"
      assert "UID:#{uid}" in master
      assert "DTSTART;TZID=Europe/Berlin:20260126T100000" in master
      assert "DTEND;TZID=Europe/Berlin:20260126T103000" in master
    end

    test "of somebody else's series is not marked as Tymeslot's" do
      {_head, _tail, uid} = split!(berlin_document(), @split_key)

      refute String.ends_with?(uid, "@tymeslot.com")
    end

    test "of Tymeslot's own series stays Tymeslot's" do
      document =
        String.replace(berlin_document(), "UID:weekly-sync@example.com", "UID:sync@tymeslot.com")

      {_head, _tail, uid} = split!(document, @split_key)

      assert String.ends_with?(uid, "@tymeslot.com")
      refute uid == "sync@tymeslot.com"
    end

    test "a COUNT of ten split at the fourth leaves seven, excluded occurrences counted" do
      {_head, tail, _uid} = split!(berlin_document(), @split_key)

      assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;COUNT=7"
    end

    test "keeps an UNTIL as it was" do
      document = String.replace(berlin_document(), "COUNT=10", "UNTIL=20260316T085959Z")

      {_head, tail, _uid} = split!(document, @split_key)

      assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;UNTIL=20260316T085959Z"
    end

    test "carries the exceptions and overrides from the slot on, under the new UID" do
      {_head, tail, uid} = split!(berlin_document(), @split_key)

      assert "EXDATE;TZID=Europe/Berlin:20260209T100000" in master_of(tail)
      refute Enum.any?(lines(tail), &(&1 =~ "20260112"))

      assert [override] = overrides_of(tail)
      assert "RECURRENCE-ID;TZID=Europe/Berlin:20260216T100000" in override
      assert "UID:#{uid}" in override
      assert "SUMMARY:Later, moved" in override
    end

    # 04:00 in New York is 10:00 in Berlin, the slot itself.
    test "takes an override named in another zone from the slot on" do
      document =
        calendar(
          @vtimezone <>
            @berlin_master <>
            override("RECURRENCE-ID;TZID=America/New_York:20260126T040000", "Moved")
        )

      {head, tail, _uid} = split!(document, @split_key)

      assert overrides_of(head) == []
      assert [moved] = overrides_of(tail)
      assert "SUMMARY:Moved" in moved
    end

    test "copies the time zone, attendees, alarms and other properties" do
      {_head, tail, _uid} = split!(berlin_document(), @split_key)
      master = master_of(tail)

      assert String.contains?(tail, "BEGIN:VTIMEZONE")
      assert "ATTENDEE;PARTSTAT=ACCEPTED:mailto:ada@example.com" in master
      assert "X-EXAMPLE-FLAG:kept" in master
      assert "TRIGGER:-PT10M" in master
    end

    test "takes the edit, moving its own slots with it" do
      # 26 January, 11:00 in Berlin (UTC+1): an hour later.
      changes = %{
        summary: "Renamed",
        start_time: ~U[2026-01-26 10:00:00Z],
        end_time: ~U[2026-01-26 10:30:00Z]
      }

      {_head, tail, _uid} = split!(berlin_document(), @split_key, changes)
      master = master_of(tail)

      assert "SUMMARY:Renamed" in master
      assert "DTSTART;TZID=Europe/Berlin:20260126T110000" in master
      assert "EXDATE;TZID=Europe/Berlin:20260209T110000" in master
      assert "RECURRENCE-ID;TZID=Europe/Berlin:20260216T110000" in hd(overrides_of(tail))
    end

    test "a move takes the UNTIL along, so the last occurrence stays" do
      # UNTIL at the last occurrence's start, 16 March 10:00 in Berlin.
      document = String.replace(berlin_document(), "COUNT=10", "UNTIL=20260316T090000Z")
      changes = %{start_time: ~U[2026-01-26 10:00:00Z], end_time: ~U[2026-01-26 10:30:00Z]}

      {_head, tail, _uid} = split!(document, @split_key, changes)

      assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;UNTIL=20260316T100000Z"
    end

    test "is refused where the whole series would be" do
      changes = %{start_time: ~D[2026-01-26], end_time: ~D[2026-01-27]}

      assert Series.split(berlin_document(), @split_key, changes, nil) ==
               {:error, :value_type_change}
    end
  end

  describe "split/5 of a series with a COUNT" do
    defp utc_series(rule, first \\ "20260101") do
      "DTSTART:#{first}T100000Z"
      |> master()
      |> String.replace("RRULE:FREQ=WEEKLY", "RRULE:" <> rule)
      |> calendar()
    end

    test "refuses a COUNT over days of the month, which it cannot count" do
      # The 1st and 15th of each month: 1 March is the fifth occurrence, so
      # a tail of 19 would be right, and a count stepping monthly makes 21.
      document = utc_series("FREQ=MONTHLY;BYMONTHDAY=1,15;COUNT=24")

      assert Series.split(document, "20260301T100000", %{summary: "Renamed"}, nil) ==
               {:error, :unsupported_rule}
    end

    test "refuses a COUNT over an ordinal weekday, which it cannot count" do
      # The second Monday of each month from 12 January: 9 March is the
      # third, so a tail of 10 would be right, and reading 2MO as MO makes 11.
      document = utc_series("FREQ=MONTHLY;BYDAY=2MO;COUNT=12", "20260112")

      assert Series.split(document, "20260309T100000", %{summary: "Renamed"}, nil) ==
               {:error, :unsupported_rule}
    end

    test "still ends such a series with an UNTIL when only the head is wanted" do
      document = utc_series("FREQ=MONTHLY;BYMONTHDAY=1,15;COUNT=24")

      assert {:ok, head} = Series.truncate(document, "20260301T100000", nil)
      assert rrule_of(head) == "RRULE:FREQ=MONTHLY;BYMONTHDAY=1,15;UNTIL=20260301T095959Z"
    end

    test "counts a start off the rule as the first occurrence" do
      # Monday and Wednesday from Tuesday 6 January: the Tuesday counts
      # (RFC 5545 3.3.10), so 6, 7 and 12 January are the first three, and
      # two come before the 12th.
      document = utc_series("FREQ=WEEKLY;BYDAY=MO,WE;COUNT=10", "20260106")

      {head, tail, _uid} = split!(document, "20260112T100000")

      assert rrule_of(head) == "RRULE:FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20260112T095959Z"
      assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=8"
    end

    test "split at the rule's first date leaves the start alone in the head" do
      document = utc_series("FREQ=WEEKLY;BYDAY=MO,WE;COUNT=10", "20260106")

      {head, tail, _uid} = split!(document, "20260107T100000")

      head_rule = "FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20260107T095959Z"
      assert rrule_of(head) == "RRULE:" <> head_rule

      assert RecurrenceExpander.count_before(
               head_rule,
               ~U[2026-01-06 10:00:00Z],
               ~U[2027-01-01 00:00:00Z]
             ) == 1

      assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=9"
    end

    test "counts past the expander's cap on occurrences" do
      # Day 601 of 800: 600 come before it, so 200 are left.
      document = utc_series("FREQ=DAILY;COUNT=800")
      key = Calendar.strftime(Date.add(~D[2026-01-01], 600), "%Y%m%dT100000")

      {_head, tail, _uid} = split!(document, key)

      assert rrule_of(tail) == "RRULE:FREQ=DAILY;COUNT=200"
    end
  end

  describe "split/5 at the first occurrence" do
    test "is an edit of every occurrence" do
      assert Series.split(berlin_document(), "20260105T100000", %{summary: "Renamed"}, nil) ==
               :first_occurrence
    end
  end

  describe "truncate/3" do
    test "is the head of the split alone" do
      {head, _tail, _uid} = split!(berlin_document(), @split_key, %{summary: "Renamed"})

      assert Series.truncate(berlin_document(), @split_key, nil) == {:ok, head}
    end
  end

  describe "round trip through the sync's parser and normaliser" do
    defp berlin_instant(%Date{} = date, %Time{} = time),
      do: date |> DateTime.new!(time, "Europe/Berlin") |> DateTime.shift_zone!("Etc/UTC")

    defp later_on_the_wall(instant, seconds) do
      instant
      |> DateTime.shift_zone!("Europe/Berlin")
      |> DateTime.to_naive()
      |> NaiveDateTime.add(seconds)
      |> DateTime.from_naive!("Europe/Berlin")
      |> DateTime.shift_zone!("Etc/UTC")
    end

    defp starts(events), do: events |> Enum.map(& &1.start_at) |> Enum.sort(DateTime)

    # 26 weekly occurrences from a winter Monday, the last in early summer, so
    # the tail runs across the change to summer time. One occurrence is
    # excluded and one moved on each side of the sixth, where it is split.
    defp round_trip_document(winter) do
      week = &Date.add(winter, 7 * &1)

      override = fn date, summary ->
        """
        BEGIN:VEVENT
        UID:weekly-sync@example.com
        RECURRENCE-ID;TZID=Europe/Berlin:#{stamp(date)}T100000
        DTSTART;TZID=Europe/Berlin:#{stamp(date)}T150000
        DURATION:PT30M
        SUMMARY:#{summary}
        END:VEVENT
        """
      end

      calendar(
        @vtimezone <>
          String.replace(
            master(
              "DTSTART;TZID=Europe/Berlin:#{stamp(winter)}T100000",
              "EXDATE;TZID=Europe/Berlin:#{stamp(week.(2))}T100000,#{stamp(week.(12))}T100000\n"
            ),
            "RRULE:FREQ=WEEKLY",
            "RRULE:FREQ=WEEKLY;COUNT=26"
          ) <> override.(week.(1), "Earlier, moved") <> override.(week.(15), "Later, moved")
      )
    end

    test "the head stops before the slot, the tail starts there edited, and nothing is lost" do
      {winter, _summer} = winter_and_summer_mondays()
      slot_date = Date.add(winter, 5 * 7)
      slot = berlin_instant(slot_date, ~T[10:00:00])
      document = round_trip_document(winter)

      # An hour later, on the wall clock of every following occurrence.
      moved = later_on_the_wall(slot, 3600)
      changes = %{summary: "Renamed", start_time: moved, end_time: DateTime.add(moved, 1800)}

      {head, tail, _uid} = split!(document, "#{stamp(slot_date)}T100000", changes)

      before = normalised_events(document)
      head_events = normalised_events(head)
      tail_events = normalised_events(tail)

      # 26 occurrences, one excluded on each side.
      assert length(before) == 24

      {earlier, following} = Enum.split_with(before, &DateTime.before?(&1.start_at, slot))
      assert starts(head_events) == starts(earlier)

      assert starts(tail_events) ==
               following |> Enum.map(&later_on_the_wall(&1.start_at, 3600)) |> Enum.sort(DateTime)

      assert hd(starts(tail_events)) == moved
      union = starts(head_events) ++ starts(tail_events)
      assert Enum.uniq(union) == union

      # The edit reached the tail's occurrences and none of the head's.
      assert Enum.reject(tail_events, &(&1.summary in ["Renamed", "Later, moved"])) == []
      assert Enum.reject(head_events, &(&1.summary in ["Weekly sync", "Earlier, moved"])) == []
    end

    test "a tail running into summer time keeps the wall clock of the series" do
      {winter, _summer} = winter_and_summer_mondays()
      slot_date = Date.add(winter, 5 * 7)

      {_head, tail, _uid} =
        split!(round_trip_document(winter), "#{stamp(slot_date)}T100000", %{summary: "Renamed"})

      berlin_times =
        tail
        |> normalised_events()
        |> Enum.reject(&(&1.summary == "Later, moved"))
        |> Enum.map(&(&1.start_at |> DateTime.shift_zone!("Europe/Berlin") |> DateTime.to_time()))
        |> Enum.uniq()

      assert berlin_times == [~T[10:00:00]]
    end

    # 19:00 in New York in winter is midnight UTC, and the head ends a moment
    # before it.
    test "an occurrence at midnight UTC is in the tail alone" do
      freeze_clock(~U[2027-01-15 12:00:00Z])
      document = calendar(master("DTSTART;TZID=America/New_York:20270107T190000"))

      {head, tail, _uid} = split!(document, "20270114T190000", %{summary: "Renamed"})

      assert starts(normalised_events(head)) == [~U[2027-01-08 00:00:00Z]]
      assert hd(starts(normalised_events(tail))) == ~U[2027-01-15 00:00:00Z]
    end

    # The clocks go forward in the night of 27 March, so the eight hours of
    # that shift end at 07:00. Ended at 06:00 it would last seven, and so would
    # every one after it.
    test "a tail starting in the night the clocks change keeps the length of the series" do
      freeze_clock(~U[2027-01-15 12:00:00Z])

      document =
        "DTSTART;TZID=Europe/Berlin:20270306T220000"
        |> master()
        |> String.replace("DURATION:PT30M", "DTEND;TZID=Europe/Berlin:20270307T060000")
        |> then(&calendar(@vtimezone <> &1))

      {_head, tail, _uid} = split!(document, "20270327T220000", %{summary: "Night shift"})

      assert "DTEND;TZID=Europe/Berlin:20270328T070000" in master_of(tail)

      lengths =
        for event <- normalised_events(tail), do: DateTime.diff(event.end_at, event.start_at)

      assert Enum.uniq(lengths) == [8 * 3600]
    end

    for zone <- ["America/New_York", "Europe/Berlin"] do
      test "a tail after the clocks change still ends on the date after, in #{zone}" do
        document =
          "DTSTART;TZID=#{unquote(zone)}:20270305T220000"
          |> master()
          |> String.replace("DURATION:PT30M", "DTEND;VALUE=DATE:20270306")
          |> calendar()

        {_head, tail, _uid} = split!(document, "20270402T220000", %{summary: "Late"})

        assert "DTEND;VALUE=DATE:20270403" in master_of(tail)
      end
    end
  end

  # RFC 5545 §3.2.19 rules the zone out, and some programs write it.
  describe "split/5 on an all-day series that names a time zone" do
    for zone <- ["Europe/Berlin", "America/New_York"] do
      test "splits it at any later date, in #{zone}" do
        document =
          "DTSTART;VALUE=DATE;TZID=#{unquote(zone)}:20270104"
          |> master()
          |> String.replace("DURATION:PT30M\n", "")
          |> String.replace("RRULE:FREQ=WEEKLY", "RRULE:FREQ=WEEKLY;COUNT=20")
          |> calendar()

        {_head, tail, _uid} = split!(document, "20270111", %{summary: "Renamed"})
        assert "DTSTART;VALUE=DATE;TZID=#{unquote(zone)}:20270111" in master_of(tail)
        assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;COUNT=19"

        # In summer time as well.
        {_head, tail, _uid} = split!(document, "20270405", %{summary: "Renamed"})
        assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;COUNT=7"

        assert Series.split(document, "20270104", %{summary: "Renamed"}, nil) ==
                 :first_occurrence
      end
    end
  end

  # From Saturday 2 October 2027, 22:00 to 03:00. The clocks go back in the night
  # of the 30th, so the five hours of that shift end at 02:00 for the second
  # time, which a time with a zone cannot say: it means the first.
  describe "split/5 at the night shift that ends in the hour the clocks repeat" do
    setup do
      freeze_clock(~U[2027-08-15 12:00:00Z])

      document =
        "DTSTART;TZID=Europe/Berlin:20271002T220000"
        |> master()
        |> String.replace("DURATION:PT30M", "DTEND;TZID=Europe/Berlin:20271003T030000")
        |> then(&calendar(@vtimezone <> &1))

      %{document: document}
    end

    defp lengths(document) do
      for event <- normalised_events(document),
          uniq: true,
          do: DateTime.diff(event.end_at, event.start_at, :minute)
    end

    defp timing_of(document),
      do: document |> master_of() |> Enum.filter(&(&1 =~ ~r/^(DTSTART|DTEND|DURATION)/))

    test "states the length instead of the end", %{document: document} do
      {_head, tail, _uid} = split!(document, "20271030T220000", %{summary: "Night shift"})

      assert timing_of(tail) == ["DTSTART;TZID=Europe/Berlin:20271030T220000", "DURATION:PT5H"]
      assert lengths(tail) == [300]
    end

    for {move, start} <- [
          {"half an hour later", ~U[2027-10-30 20:30:00Z]},
          {"to the next night", ~U[2027-10-31 21:00:00Z]}
        ] do
      test "keeps the length when moved #{move}", %{document: document} do
        changes = %{start_time: unquote(Macro.escape(start))}
        changes = Map.put(changes, :end_time, DateTime.add(changes.start_time, 5, :hour))

        {_head, tail, _uid} = split!(document, "20271030T220000", changes)

        assert hd(starts(normalised_events(tail))) == changes.start_time
        assert lengths(tail) == [300]
      end
    end

    test "takes a new length", %{document: document} do
      changes = %{start_time: ~U[2027-10-30 20:00:00Z], end_time: ~U[2027-10-31 02:30:00Z]}
      {_head, tail, _uid} = split!(document, "20271030T220000", changes)

      assert timing_of(tail) == [
               "DTSTART;TZID=Europe/Berlin:20271030T220000",
               "DTEND;TZID=Europe/Berlin:20271031T033000"
             ]

      assert lengths(tail) == [390]
    end
  end

  # The clocks go forward at 02:00 on Sunday 28 March 2027, so a 02:30 series
  # shows at 03:00 on that date alone.
  describe "split/5 at an occurrence whose time the clocks skip" do
    setup do
      freeze_clock(~U[2027-01-15 12:00:00Z])

      document =
        calendar(
          @vtimezone <>
            master(
              "DTSTART;TZID=Europe/Berlin:20270307T023000",
              "EXDATE;TZID=Europe/Berlin:20270411T023000\n"
            )
        )

      %{document: document}
    end

    defp berlin_clock(document) do
      for event <- Enum.take(normalised_events(document), 3) do
        start = DateTime.shift_zone!(event.start_at, "Europe/Berlin")
        {DateTime.to_naive(start), DateTime.diff(event.end_at, event.start_at, :minute)}
      end
    end

    test "keeps the later occurrences at the time of the series", %{document: document} do
      {head, tail, _uid} = split!(document, "20270328T030000", %{summary: "Renamed"})

      assert "DTSTART;TZID=Europe/Berlin:20270328T023000" in master_of(tail)

      assert berlin_clock(tail) == [
               {~N[2027-03-28 03:00:00], 30},
               {~N[2027-04-04 02:30:00], 30},
               {~N[2027-04-18 02:30:00], 30}
             ]

      assert length(normalised_events(head)) == 3
    end

    test "leaves them there when the edit states the time shown", %{document: document} do
      changes = %{start_time: ~U[2027-03-28 01:00:00Z], end_time: ~U[2027-03-28 01:30:00Z]}
      {_head, tail, _uid} = split!(document, "20270328T030000", changes)

      assert "DTSTART;TZID=Europe/Berlin:20270328T023000" in master_of(tail)
      assert "DURATION:PT30M" in master_of(tail)
    end

    test "moves them to the time the event was given, exceptions and all", ctx do
      # From the 03:00 shown to 05:00.
      changes = %{start_time: ~U[2027-03-28 03:00:00Z], end_time: ~U[2027-03-28 03:30:00Z]}
      {_head, tail, _uid} = split!(ctx.document, "20270328T030000", changes)

      assert berlin_clock(tail) == [
               {~N[2027-03-28 05:00:00], 30},
               {~N[2027-04-04 05:00:00], 30},
               {~N[2027-04-18 05:00:00], 30}
             ]
    end

    test "keeps the length of a series that states its end", %{document: document} do
      document =
        String.replace(document, "DURATION:PT30M", "DTEND;TZID=Europe/Berlin:20270307T030000")

      {_head, tail, _uid} = split!(document, "20270328T030000", %{summary: "Renamed"})
      assert for({_start, minutes} <- berlin_clock(tail), do: minutes) == [30, 30, 30]
    end

    test "can be split again further on", %{document: document} do
      {_head, tail, _uid} = split!(document, "20270328T030000", %{summary: "Renamed"})
      {head, _tail, _uid} = split!(tail, "20270418T023000", %{summary: "Again"})

      assert berlin_clock(head) == [
               {~N[2027-03-28 03:00:00], 30},
               {~N[2027-04-04 02:30:00], 30}
             ]
    end

    test "is told by the date before when the hour skipped ends at midnight" do
      # The clocks go from 23:00 to midnight on Saturday 27 March in Nuuk.
      document = calendar(master("DTSTART;TZID=America/Nuuk:20270306T233000"))
      {_head, tail, _uid} = split!(document, "20270328T000000", %{summary: "Renamed"})

      assert "DTSTART;TZID=America/Nuuk:20270327T233000" in master_of(tail)

      # The following Saturday, half past eleven in summer time (UTC-1).
      assert [~U[2027-03-28 01:00:00Z], ~U[2027-04-04 00:30:00Z] | _later] =
               starts(normalised_events(tail))
    end
  end

  test "split/5 counts the dates of a series that starts where the clocks skip" do
    # Saturdays at 23:30 in Nuuk, the first of which shows on the Sunday.
    document =
      "DTSTART;TZID=America/Nuuk:20270327T233000"
      |> master()
      |> String.replace("RRULE:FREQ=WEEKLY", "RRULE:FREQ=WEEKLY;BYDAY=SA;COUNT=4")
      |> calendar()

    {_head, tail, _uid} = split!(document, "20270403T233000", %{summary: "Renamed"})
    assert rrule_of(tail) == "RRULE:FREQ=WEEKLY;BYDAY=SA;COUNT=3"
  end

  # Mondays at 19:00 on the owner's clock, ended by the wall clock of the last
  # one stamped as UTC. The sync shows that one, so it can be split there.
  test "split/5 is made at the last date of a floating series ended in UTC" do
    document =
      "DTSTART:20260511T190000"
      |> master()
      |> String.replace("RRULE:FREQ=WEEKLY", "RRULE:FREQ=WEEKLY;UNTIL=20260601T190000Z")
      |> calendar()

    {head, tail, _uid} =
      split!(document, "20260601T190000", %{summary: "Renamed"}, "America/Los_Angeles")

    assert rrule_of(head) == "RRULE:FREQ=WEEKLY;UNTIL=20260601T185959"
    assert "DTSTART:20260601T190000" in master_of(tail)
    assert "SUMMARY:Renamed" in master_of(tail)
  end

  describe "split/5 at a date the series lists beside its rule" do
    # Mondays from 4 January 2027, and Thursday 11 February.
    defp listed_document(rule) do
      "DTSTART;TZID=Europe/Berlin:20270104T100000"
      |> master("RDATE;TZID=Europe/Berlin:20270211T100000,20270308T100000\n")
      |> String.replace("RRULE:FREQ=WEEKLY", rule)
      |> then(&calendar(@vtimezone <> &1))
    end

    for rule <- ["RRULE:FREQ=WEEKLY", "RRULE:FREQ=WEEKLY;BYDAY=MO;COUNT=10"] do
      test "is refused, repeating by #{rule}" do
        document = listed_document(unquote(rule))

        assert Series.split(document, "20270211T100000", %{summary: "Renamed"}, nil) ==
                 {:error, :not_on_rule}
      end

      test "is made at the dates of the rule all the same, repeating by #{rule}" do
        document = listed_document(unquote(rule))

        # The second is listed as well.
        for key <- ["20270215T100000", "20270308T100000"] do
          assert {:ok, _halves} = Series.split(document, key, %{summary: "Renamed"}, nil)
        end
      end
    end

    test "still ends the series there when only the head is wanted" do
      assert {:ok, head} =
               Series.truncate(listed_document("RRULE:FREQ=WEEKLY"), "20270211T100000", nil)

      assert rrule_of(head) == "RRULE:FREQ=WEEKLY;UNTIL=20270211T085959Z"
    end
  end
end
