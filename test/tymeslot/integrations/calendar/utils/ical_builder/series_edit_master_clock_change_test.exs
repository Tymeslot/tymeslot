defmodule Tymeslot.Integrations.Calendar.ICalBuilder.SeriesEditMasterClockChangeTest do
  @moduledoc """
  Editing every occurrence of a series (`Series.edit_master/4`) from one in a
  night the clocks change: the series keeps its length, which on that night is
  not what the clock reads.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  import Tymeslot.Test.ICalSeriesFixtures

  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series

  # The clocks go back in the night of 30 October 2027, and forward in that of 27
  # March, in Berlin.
  defp night_shift(start, finish) do
    "DTSTART;TZID=Europe/Berlin:#{start}"
    |> master()
    |> String.replace("DURATION:PT30M", "DTEND;TZID=Europe/Berlin:#{finish}")
    |> then(&calendar(vtimezone() <> &1))
  end

  test "leaves the length alone when the edit does" do
    document = night_shift("20271002T220000", "20271003T030000")

    # Five hours from 22:00 on that night, which the clock reads as four.
    changes = %{start_time: ~U[2027-10-30 20:00:00Z], end_time: ~U[2027-10-31 01:00:00Z]}

    assert {:ok, result} = Series.edit_master(document, "20271030T220000", changes, nil)
    assert "DTSTART;TZID=Europe/Berlin:20271002T220000" in lines(result)
    assert "DTEND;TZID=Europe/Berlin:20271003T030000" in lines(result)
  end

  test "keeps the length of a series moved off it" do
    # Five hours, though the clock reads six.
    document = night_shift("20270327T220000", "20270328T040000")
    changes = %{start_time: ~U[2027-04-04 20:00:00Z], end_time: ~U[2027-04-05 01:00:00Z]}

    assert {:ok, result} = Series.edit_master(document, "20270403T220000", changes, nil)
    assert "DTSTART;TZID=Europe/Berlin:20270328T220000" in lines(result)
    assert "DTEND;TZID=Europe/Berlin:20270329T030000" in lines(result)
  end

  defp day_long(extra \\ "") do
    "DTSTART;TZID=Europe/Berlin:20270313T120000"
    |> master()
    |> String.replace("DURATION:PT30M", "DURATION:P1D")
    |> then(&calendar(vtimezone() <> &1 <> extra))
  end

  test "leaves a length in days alone when the edit does" do
    # Noon to noon, which is 23 hours in that night.
    changes = %{start_time: ~U[2027-03-27 11:00:00Z], end_time: ~U[2027-03-28 10:00:00Z]}

    assert {:ok, result} = Series.edit_master(day_long(), "20270327T120000", changes, nil)
    assert "DURATION:P1D" in lines(result)
  end

  test "resizes a date that states the length in days as an end" do
    override = """
    BEGIN:VEVENT
    UID:weekly-sync@example.com
    RECURRENCE-ID;TZID=Europe/Berlin:20270410T120000
    DTSTART;TZID=Europe/Berlin:20270410T140000
    DTEND;TZID=Europe/Berlin:20270411T140000
    SUMMARY:Later
    END:VEVENT
    """

    # The date of 20 March, now two hours long.
    changes = %{start_time: ~U[2027-03-20 11:00:00Z], end_time: ~U[2027-03-20 13:00:00Z]}

    assert {:ok, result} =
             Series.edit_master(day_long(override), "20270320T120000", changes, nil)

    assert [_master, later] = vevents(result)
    assert "DTEND;TZID=Europe/Berlin:20270410T160000" in later
  end
end
