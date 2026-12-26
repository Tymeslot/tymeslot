defmodule Tymeslot.Integrations.Calendar.ICalNormaliserChangedDateTest do
  @moduledoc """
  Which date of a series a `RECURRENCE-ID` stands for, by the form it is written
  in: the changed date is filed over the one it replaces, whatever the form.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.Test.ICalSeriesFixtures

  @uid "weekly-sync@example.com"
  @berlin "Europe/Berlin"
  @new_york "America/New_York"

  describe "a date named in another zone than the series'" do
    # The two zones change their clocks weeks apart, so no one difference
    # between them holds all year.
    test "is the one at that instant, on both sides of a change of the clocks" do
      {winter, summer} = winter_and_summer_mondays()

      for date <- [winter, summer] do
        document =
          calendar(
            vtimezone() <>
              master("DTSTART;TZID=#{@berlin}:#{stamp(winter)}T100000") <>
              changed("RECURRENCE-ID;TZID=#{@new_york}:#{in_new_york(date)}", date)
          )

        assert [changed] = on(document, date)
        assert {changed.uid, changed.summary} == {"#{@uid}_#{stamp(date)}T100000", "Changed"}
        assert changed.former_uids == [{"#{@uid}_#{in_new_york(date)}", nil}]
      end
    end

    test "is the one at that instant of a series in UTC" do
      {winter, summer} = winter_and_summer_mondays()

      document =
        calendar(
          master("DTSTART:#{stamp(winter)}T080000Z") <>
            changed("RECURRENCE-ID;TZID=#{@berlin}:#{stamp(summer)}T100000", summer)
        )

      assert [%{summary: "Changed"} = changed] = on(document, summer)
      assert changed.uid == "#{@uid}_#{stamp(summer)}T080000"
    end

    test "is the hour as written when nothing says what zone that is" do
      {winter, summer} = winter_and_summer_mondays()

      document =
        calendar(
          vtimezone() <>
            master("DTSTART;TZID=#{@berlin}:#{stamp(winter)}T100000") <>
            changed("RECURRENCE-ID;TZID=Nowhere/Land:#{stamp(summer)}T100000", summer)
        )

      assert [%{summary: "Changed"} = changed] = on(document, summer)
      assert changed.uid == "#{@uid}_#{stamp(summer)}T100000"
    end

    test "is the hour as written in a series that names no zone" do
      {winter, summer} = winter_and_summer_mondays()

      document =
        calendar(
          master("DTSTART:#{stamp(winter)}T100000") <>
            changed("RECURRENCE-ID;TZID=#{@berlin}:#{stamp(summer)}T100000", summer)
        )

      assert [%{summary: "Changed"} = changed] = on(document, summer)
      assert changed.uid == "#{@uid}_#{stamp(summer)}T100000"
    end

    test "is the hour as written when the series is not in the file" do
      {_winter, summer} = winter_and_summer_mondays()
      named = "RECURRENCE-ID;TZID=#{@new_york}:#{in_new_york(summer)}"

      assert [changed] = summer |> then(&calendar(changed(named, &1))) |> normalised_events()
      assert {changed.uid, changed.former_uids} == {"#{@uid}_#{in_new_york(summer)}", []}
    end
  end

  test "a date named in the series' own zone was never filed otherwise" do
    {winter, summer} = winter_and_summer_mondays()

    document =
      calendar(
        vtimezone() <>
          master("DTSTART;TZID=#{@berlin}:#{stamp(winter)}T100000") <>
          changed("RECURRENCE-ID;TZID=#{@berlin}:#{stamp(summer)}T100000", summer)
      )

    assert [%{summary: "Changed", former_uids: []}] = on(document, summer)
  end

  # The date, moved to 17:00 in Berlin.
  defp changed(recurrence_id, date) do
    """
    BEGIN:VEVENT
    UID:#{@uid}
    DTSTAMP:20260401T090000Z
    #{recurrence_id}
    DTSTART;TZID=#{@berlin}:#{stamp(date)}T170000
    DURATION:PT30M
    SUMMARY:Changed
    END:VEVENT
    """
  end

  defp on(document, date) do
    document
    |> normalised_events()
    |> Enum.filter(&(&1.start_at && DateTime.to_date(&1.start_at) == date))
  end

  # 10:00 in Berlin on `date`.
  defp in_new_york(date) do
    date
    |> DateTime.new!(~T[10:00:00], @berlin)
    |> DateTime.shift_zone!(@new_york)
    |> Calendar.strftime("%Y%m%dT%H%M%S")
  end
end
