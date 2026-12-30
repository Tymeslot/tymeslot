defmodule Tymeslot.Integrations.Calendar.CalDAV.SeriesTimingTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.CalDAV.SeriesTiming

  @zone "Europe/Berlin"

  defp series(lines) do
    Enum.join(
      ["BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:weekly@example.com"] ++
        lines ++ ["SUMMARY:Weekly sync", "END:VEVENT", "END:VCALENDAR", ""],
      "\r\n"
    )
  end

  defp weekly(rule, extra \\ []),
    do:
      series(
        ["DTSTART;TZID=Europe/Berlin:20260105T100000", "DURATION:PT30M", "RRULE:" <> rule] ++
          extra
      )

  describe "compare/4" do
    test "a rule spelt another way is the rule that was sent" do
      before = weekly("FREQ=WEEKLY;BYDAY=MO,WE")
      sent = weekly("FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20260126T085959Z")
      current = weekly("UNTIL=20260126T085959Z;INTERVAL=1;WKST=MO;BYDAY=WE,MO;FREQ=WEEKLY")

      assert SeriesTiming.compare(before, sent, current, @zone) == :applied
      assert SeriesTiming.compare(before, sent, before, @zone) == :unchanged
    end

    test "excluded slots compare whatever lines they are spread over" do
      before = weekly("FREQ=WEEKLY", ["EXDATE;TZID=Europe/Berlin:20260112T100000"])

      sent =
        weekly("FREQ=WEEKLY", ["EXDATE;TZID=Europe/Berlin:20260112T100000,20260119T100000"])

      # 10:00 in Berlin (UTC+1) in January is 09:00 UTC.
      current =
        weekly("FREQ=WEEKLY", [
          "EXDATE:20260119T090000Z",
          "EXDATE;TZID=Europe/Berlin:20260112T100000"
        ])

      assert SeriesTiming.compare(before, sent, current, @zone) == :applied
    end

    test "a floating series is told by its hours, however the server names their zone" do
      before = series(["DTSTART:20260105T100000", "DURATION:PT30M", "RRULE:FREQ=WEEKLY"])
      sent = String.replace(before, "T100000", "T110000")

      assert SeriesTiming.compare(before, sent, sent, @zone) == :applied
      assert SeriesTiming.compare(before, sent, before, @zone) == :unchanged
      assert SeriesTiming.moved?(before, sent, @zone)

      rewritten = String.replace(sent, "DTSTART:", "DTSTART;TZID=Europe/Berlin:")
      assert SeriesTiming.compare(before, sent, rewritten, @zone) == :applied
      refute SeriesTiming.moved?(sent, rewritten, @zone)
    end

    test "a start neither as it was nor as it was sent is somebody else's" do
      before = weekly("FREQ=WEEKLY")
      sent = String.replace(before, "T100000", "T110000")
      current = String.replace(before, "T100000", "T140000")

      assert SeriesTiming.compare(before, sent, current, @zone) == :changed
    end

    test "an end written as a duration is the same end" do
      before = weekly("FREQ=WEEKLY")
      sent = String.replace(before, "DURATION:PT30M", "DURATION:PT1H")

      current =
        String.replace(
          before,
          "DURATION:PT30M",
          "DTEND;TZID=Europe/Berlin:20260105T110000"
        )

      assert SeriesTiming.compare(before, sent, current, @zone) == :applied
    end

    test "a length in days written as an end is the same length" do
      before = String.replace(weekly("FREQ=WEEKLY"), "DURATION:PT30M", "DURATION:P2D")
      sent = String.replace(before, "DURATION:P2D", "DURATION:P1D")

      current =
        String.replace(before, "DURATION:P2D", "DTEND;TZID=Europe/Berlin:20260106T100000")

      assert SeriesTiming.compare(before, sent, current, @zone) == :applied
    end

    test "a write that changed no timing cannot be told by it" do
      before = weekly("FREQ=WEEKLY")
      sent = String.replace(before, "Weekly sync", "Renamed")

      assert SeriesTiming.compare(before, sent, sent, @zone) == :unproven
    end
  end

  describe "moved?/3" do
    test "only a new start moves the series" do
      before = weekly("FREQ=WEEKLY")

      assert SeriesTiming.moved?(before, String.replace(before, "T100000", "T110000"), @zone)
      refute SeriesTiming.moved?(before, String.replace(before, "PT30M", "PT1H"), @zone)
    end
  end

  describe "ends_before?/3" do
    test "by the rule's last instant" do
      ended = weekly("FREQ=WEEKLY;UNTIL=20260126T085959Z")

      assert SeriesTiming.ends_before?(ended, "20260126T100000", @zone)
      refute SeriesTiming.ends_before?(ended, "20260119T100000", @zone)
    end

    test "by a count that has run out" do
      # 5, 12 and 19 January.
      three = weekly("FREQ=WEEKLY;COUNT=3")

      assert SeriesTiming.ends_before?(three, "20260126T100000", @zone)
      refute SeriesTiming.ends_before?(three, "20260119T100000", @zone)
    end

    test "by a count of a series that starts where the clocks skip" do
      # Saturdays at 23:30 in Nuuk, the first of which shows on the Sunday.
      two =
        series([
          "DTSTART;TZID=America/Nuuk:20270327T233000",
          "DURATION:PT30M",
          "RRULE:FREQ=WEEKLY;BYDAY=SA;COUNT=2"
        ])

      refute SeriesTiming.ends_before?(two, "20270403T233000", "America/Nuuk")
      assert SeriesTiming.ends_before?(two, "20270410T233000", "America/Nuuk")
    end

    test "an all-day series, whose last day is part of it" do
      ended = series(["DTSTART;VALUE=DATE:20260105", "RRULE:FREQ=WEEKLY;UNTIL=20260119"])

      assert SeriesTiming.ends_before?(ended, "20260126", @zone)
      refute SeriesTiming.ends_before?(ended, "20260119", @zone)
    end

    # The zone of a floating series is that of the calendar's owner, which the
    # caller has from the cached row. The last occurrence, 10:00 on 26 January,
    # is 09:00 UTC in Berlin.
    test "a floating series, on its owner's clock" do
      floating = &series(["DTSTART:20260105T100000", "DURATION:PT30M", "RRULE:" <> &1])
      ended = floating.("FREQ=WEEKLY;UNTIL=20260126T090000Z")

      refute SeriesTiming.ends_before?(ended, "20260126T100000", @zone)
      assert SeriesTiming.ends_before?(ended, "20260202T100000", @zone)

      ended = floating.("FREQ=WEEKLY;UNTIL=20260126T095959")

      refute SeriesTiming.ends_before?(ended, "20260119T100000", @zone)
      assert SeriesTiming.ends_before?(ended, "20260126T100000", @zone)

      three = floating.("FREQ=WEEKLY;COUNT=3")

      refute SeriesTiming.ends_before?(three, "20260119T100000", @zone)
      assert SeriesTiming.ends_before?(three, "20260126T100000", @zone)
    end

    test "a series without an end never does" do
      refute SeriesTiming.ends_before?(weekly("FREQ=WEEKLY"), "20300107T100000", @zone)
    end
  end
end
