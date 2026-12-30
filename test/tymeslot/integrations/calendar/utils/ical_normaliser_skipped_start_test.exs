defmodule Tymeslot.Integrations.Calendar.ICalNormaliserSkippedStartTest do
  @moduledoc """
  A synced series that starts at a time the clocks skip on its first date: that
  date shows after the skipped hour, and every later one at the time written.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]
  import Tymeslot.Test.ICalSeriesFixtures

  # The clocks go forward at 02:00 on Sunday 28 March 2027 in Berlin.
  setup do
    freeze_clock(~U[2027-01-15 12:00:00Z])
  end

  defp starts(dtstart, extra \\ "", timezone \\ "Europe/Berlin") do
    dtstart
    |> master(extra)
    |> String.replace("FREQ=WEEKLY", "FREQ=WEEKLY;COUNT=3")
    |> then(&calendar(vtimezone() <> &1))
    |> normalised_events()
    |> Enum.map(&(&1.start_at |> DateTime.shift_zone!(timezone) |> DateTime.to_naive()))
  end

  test "repeats at the time written" do
    assert starts("DTSTART;TZID=Europe/Berlin:20270328T023000") == [
             ~N[2027-03-28 03:00:00],
             ~N[2027-04-04 02:30:00],
             ~N[2027-04-11 02:30:00]
           ]
  end

  test "repeats on the day written when the skipped hour ends at midnight" do
    assert starts("DTSTART;TZID=America/Nuuk:20270327T233000", "", "America/Nuuk") == [
             ~N[2027-03-28 00:00:00],
             ~N[2027-04-03 23:30:00],
             ~N[2027-04-10 23:30:00]
           ]
  end

  test "leaves out a later date it excludes" do
    assert starts(
             "DTSTART;TZID=Europe/Berlin:20270328T023000",
             "EXDATE;TZID=Europe/Berlin:20270404T023000\n"
           ) == [~N[2027-03-28 03:00:00], ~N[2027-04-11 02:30:00]]
  end
end
