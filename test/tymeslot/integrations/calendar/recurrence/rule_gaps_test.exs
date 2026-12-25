defmodule Tymeslot.Integrations.Calendar.Recurrence.RuleGapsTest do
  use ExUnit.Case, async: true

  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.Recurrence.RuleGaps

  @start ~U[2026-03-02 09:00:00Z]
  @now ~U[2026-06-01 12:00:00Z]

  defp gap(rrule, start \\ @start), do: RuleGaps.reason(rrule, start, @now)

  test "a rule that is followed in full has no gap" do
    for rule <- [
          "FREQ=DAILY",
          "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE;WKST=MO",
          "FREQ=MONTHLY;BYDAY=2TU",
          "FREQ=YEARLY;BYMONTH=3;BYMONTHDAY=2;UNTIL=20300101T000000Z"
        ],
        do: assert(gap(rule) == nil, rule)
  end

  test "a series repeating more often than daily is shown in part" do
    for rule <- ["FREQ=HOURLY", "FREQ=HOURLY;INTERVAL=4", "RRULE:FREQ=MINUTELY;BYDAY=MO"],
        do: assert(gap(rule) == "unsupported recurrence rule", rule)
  end

  test "a rule nothing can be made of is shown in part" do
    assert gap("INTERVAL=2") == "unsupported recurrence rule"
    assert gap("nonsense") == "unsupported recurrence rule"
  end

  test "names the parts that are not followed" do
    assert gap("FREQ=DAILY;BYMINUTE=0,30;BYHOUR=9,15") ==
             "unsupported recurrence rule parts: BYHOUR, BYMINUTE"

    assert gap("FREQ=YEARLY;BYYEARDAY=100") ==
             "unsupported recurrence rule parts: BYYEARDAY"
  end

  test "parts that repeat the start's own time change nothing" do
    assert gap("FREQ=DAILY;BYHOUR=9;BYMINUTE=0;BYSECOND=0") == nil
    assert gap("FREQ=DAILY;BYHOUR=10") == "unsupported recurrence rule parts: BYHOUR"
  end

  test "parts that name a time say nothing about an all-day series" do
    assert gap("FREQ=DAILY;BYHOUR=9,15", ~D[2026-03-02]) == nil
  end

  test "the default calendar and its handling of missing dates change nothing" do
    assert gap("RSCALE=GREGORIAN;FREQ=MONTHLY;SKIP=OMIT;BYMONTHDAY=31") == nil

    assert gap("RSCALE=HEBREW;FREQ=YEARLY") ==
             "unsupported recurrence rule parts: RSCALE"
  end

  test "a series that is over is not reported" do
    for rule <- [
          "FREQ=HOURLY;UNTIL=20260530T000000Z",
          "FREQ=HOURLY;COUNT=48",
          "FREQ=DAILY;BYHOUR=9,15;UNTIL=20260501T000000Z",
          "FREQ=DAILY;BYHOUR=9,15;COUNT=10"
        ],
        do: assert(gap(rule) == nil, rule)
  end

  test "dates that could not be read are reported while any that were are to come" do
    listed = &RuleGaps.listed_reason(&1, &2, @now)

    assert listed.("unreadable RDATE", [@start, ~U[2026-07-01 09:00:00Z]]) == "unreadable RDATE"
    assert listed.("unreadable RDATE", [@start, ~D[2026-05-01]]) == nil
    assert listed.(nil, [~U[2026-07-01 09:00:00Z]]) == nil
  end

  test "a series is over once its rule and every date it lists are" do
    ended? = &RuleGaps.ended?(&1, [@start | &2], @now)

    assert ended?.(nil, [])
    assert ended?.("FREQ=DAILY;COUNT=5", [~D[2026-05-01]])
    assert ended?.("FREQ=HOURLY;COUNT=5", [])
    refute ended?.("FREQ=DAILY;COUNT=5", [~U[2026-07-01 09:00:00Z]])
    refute ended?.("FREQ=DAILY", [])
    refute ended?.("FREQ=HOURLY", [])
  end

  test "a series that still runs is reported, whatever ends it" do
    for rule <- [
          "FREQ=HOURLY;UNTIL=20260602T000000Z",
          "FREQ=HOURLY;COUNT=4800",
          "FREQ=HOURLY;COUNT=10;BYDAY=FR",
          "FREQ=HOURLY;COUNT=99999999999999999999"
        ],
        do: assert(gap(rule) == "unsupported recurrence rule", rule)
  end
end
