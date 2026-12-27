defmodule Tymeslot.Integrations.Calendar.Recurrence.SteppingCostTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.Recurrence.SteppingCost
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @first ~U[2016-01-05 09:00:00Z]
  @range_start ~U[2026-06-01 00:00:00Z]
  @range_end ~U[2029-06-01 00:00:00Z]

  describe "starts/4" do
    for rule <- [
          "FREQ=DAILY;COUNT=5000",
          "FREQ=DAILY;INTERVAL=3;COUNT=5000",
          "FREQ=DAILY;BYDAY=MO,WE;COUNT=5000",
          "FREQ=WEEKLY;COUNT=5000",
          "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;COUNT=5000",
          "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;COUNT=300",
          "FREQ=MONTHLY;COUNT=60",
          "FREQ=MONTHLY;BYDAY=2TU,-1FR;COUNT=5000",
          "FREQ=MONTHLY;BYDAY=2TU,-1FR;COUNT=60",
          "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1;COUNT=60",
          "FREQ=YEARLY;BYMONTH=1,7;BYMONTHDAY=1,2,3;COUNT=5000",
          "FREQ=YEARLY;BYDAY=MO;COUNT=5000"
        ] do
      test "is no less than the starts #{rule} finds before the range" do
        found = RecurrenceExpander.count_before(unquote(rule), @first, @range_start)

        assert found >= 50
        assert cost(unquote(rule)) >= found
      end
    end

    test "counts the dates a rule passes over without ever selecting one" do
      assert cost("FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30;COUNT=1") > 400
    end

    test "counts those of an event so long that it starts far before the range" do
      rule = "FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30"
      long = %{start_time: @first, end_time: DateTime.add(@first, 3_650, :day)}

      assert SteppingCost.starts(rule, long, @range_start, @range_end) > 3 * cost(rule)
    end

    test "rises with the length of the lists every date is compared with" do
      days = for nth <- 1..50, day <- ~w(MO TU WE TH FR), do: "#{nth}#{day}"
      rule = &"FREQ=MONTHLY;BYDAY=#{Enum.join(&1, ",")};BYMONTH=1;COUNT=1"

      assert cost(rule.(days)) > 20 * cost(rule.(["1MO"]))
    end

    test "is next to nothing for a series that ended by its COUNT long ago" do
      assert cost("FREQ=DAILY;COUNT=5") < 10
      assert cost("FREQ=WEEKLY;BYDAY=TU,TH;COUNT=10") < 20
    end

    test "is next to nothing for a series without an end, whatever its age" do
      assert cost("FREQ=WEEKLY;BYDAY=MO") < 50
      assert cost("FREQ=YEARLY;BYMONTH=3;BYMONTHDAY=14") < 50
    end

    test "is worked out for an all-day series, and for one without an end time" do
      all_day = %{start_time: ~D[2016-01-05], end_time: ~D[2016-01-06]}
      endless = %{start_time: @first, end_time: nil}

      for event <- [all_day, endless] do
        assert SteppingCost.starts("FREQ=DAILY;COUNT=3000", event, @range_start, @range_end) >=
                 3_000
      end
    end

    test "is nothing for a rule that cannot be read, which is not followed" do
      assert cost("FREQ=HOURLY;COUNT=99999") == 0
    end
  end

  defp cost(rule) do
    event = %{start_time: @first, end_time: DateTime.add(@first, 1, :hour)}
    SteppingCost.starts(rule, event, @range_start, @range_end)
  end
end
