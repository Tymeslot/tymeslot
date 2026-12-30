defmodule Tymeslot.CalendarGrid.IcsImport.LimitsTest do
  @moduledoc """
  What planning an `.ics` import may cost. Finding which listed dates a repeat
  rule makes means following the rule, so a file whose rules together take too
  long to follow is refused, and a large export is still planned in full.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit
  @moduletag :capture_log

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.CalendarGrid.IcsImport

  defp file(vevents) do
    Enum.join(["BEGIN:VCALENDAR", "VERSION:2.0"] ++ vevents ++ ["END:VCALENDAR"], "\r\n")
  end

  defp vevent(uid, lines) do
    Enum.join(
      ["BEGIN:VEVENT", "UID:#{uid}", "SUMMARY:Standup", "DURATION:PT15M"] ++
        lines ++ ["END:VEVENT"],
      "\r\n"
    )
  end

  defp repeated(count, lines),
    do: file(for n <- 1..count, do: vevent("e#{n}", ["DTSTART:20260105T090000Z" | lines]))

  # Counted daily from 2026 to a date listed in 2125: 36,000 starts or so.
  @counted_for_a_century ["RRULE:FREQ=DAILY;COUNT=40000", "RDATE:21251231T100000Z"]

  test "refuses a file whose rules cost too much together, though each alone does not" do
    assert {:ok, %{events: [_series, _listed]}} =
             IcsImport.plan(repeated(1, @counted_for_a_century))

    assert IcsImport.plan(repeated(6, @counted_for_a_century)) == {:error, :too_large}
  end

  # Following the rules ends in the same refusal, at the two-minute planning
  # limit, so the timeout is what fails a regression to it. It stays under that
  # limit, with room for a busy machine.
  @tag timeout: 60_000
  test "refuses such a file without following its rules, however many it holds" do
    assert IcsImport.plan(repeated(5_000, @counted_for_a_century)) == {:error, :too_large}
  end

  test "refuses a series split where its count takes too long to reach" do
    split =
      vevent("e1", [
        "RECURRENCE-ID;RANGE=THISANDFUTURE:29990101T090000Z",
        "DTSTART:29990101T100000Z"
      ])

    content = fn rule ->
      file([vevent("e1", ["DTSTART:20260105T090000Z", "RRULE:#{rule}"]), split])
    end

    assert IcsImport.plan(content.("FREQ=DAILY;COUNT=900000")) == {:error, :too_large}
    assert {:ok, %{series: 2}} = IcsImport.plan(content.("FREQ=DAILY"))
  end

  test "follows a rule without a count only around the listed dates, however far off" do
    lines = ["RRULE:FREQ=DAILY", "RDATE:21160105T090000Z,21160106T100000Z"]

    assert {:ok, plan} = IcsImport.plan(repeated(300, lines))

    singles = Enum.reject(plan.events, &Map.has_key?(&1, :recurrence_rule))
    assert Enum.map(singles, & &1.start_time) == List.duplicate(~U[2116-01-06 10:00:00Z], 300)
    assert plan.series == 300
  end

  test "plans hundreds of series that list dates over a year" do
    for {rule, extra} <- [
          {"FREQ=WEEKLY;BYDAY=MO,WE", []},
          {"FREQ=WEEKLY;BYDAY=MO,WE;COUNT=20", [~U[2026-12-28 09:00:00Z]]}
        ] do
      # A Monday the rule makes, a Tuesday it does not, and a Monday past the count.
      lines = ["RRULE:#{rule}", "RDATE:20260112T090000Z,20260113T090000Z,20261228T090000Z"]

      assert {:ok, plan} = IcsImport.plan(repeated(300, lines))
      assert plan.series == 300

      singles = Enum.reject(plan.events, &Map.has_key?(&1, :recurrence_rule))

      assert Enum.frequencies_by(singles, & &1.start_time) ==
               Map.new([~U[2026-01-13 09:00:00Z] | extra], &{&1, 300})
    end
  end

  test "refuses a file that takes longer to plan than it may" do
    content = repeated(300, ["RRULE:FREQ=DAILY", "RDATE:20260112T100000Z"])
    assert {:ok, _plan} = IcsImport.plan(content)

    with_scoped_config(:tymeslot, :ics_import_max_plan_ms, 0)
    assert IcsImport.plan(content) == {:error, :too_large}
  end
end
