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

  describe "a date of an all-day series" do
    for {form, name, time} <- [
          {"its date", "RECURRENCE-ID;VALUE=DATE:", ""},
          {"local midnight", "RECURRENCE-ID:", "T000000"},
          {"midnight east of Greenwich", "RECURRENCE-ID;TZID=Europe/Berlin:", "T000000"},
          {"midnight west of it", "RECURRENCE-ID;TZID=America/New_York:", "T000000"},
          {"midnight in UTC", "RECURRENCE-ID:", "T000000Z"}
        ] do
      test "is the date written when it is named by #{form}" do
        {winter, summer} = winter_and_summer_mondays()
        key = &"#{@uid}_#{stamp(&1)}"
        named = "#{unquote(name)}#{stamp(summer)}#{unquote(time)}"

        events =
          [master("DTSTART;VALUE=DATE:#{stamp(winter)}"), changed_day(named, Date.add(summer, 2))]
          |> Enum.join()
          |> calendar()
          |> normalised_events()

        assert [changed] = Enum.filter(events, &(&1.uid == key.(summer)))
        assert {changed.summary, changed.start_date} == {"Changed", Date.add(summer, 2)}

        former = if unquote(time) == "", do: [], else: [{key.(summer) <> "T000000", nil}]
        assert changed.former_uids == former

        # No other date gave way to it.
        for neighbour <- [Date.add(summer, -7), Date.add(summer, 7)],
            do:
              assert(
                [%{summary: "Weekly sync"}] = Enum.filter(events, &(&1.uid == key.(neighbour)))
              )
      end
    end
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

  defp changed_day(recurrence_id, moved_to) do
    """
    BEGIN:VEVENT
    UID:#{@uid}
    DTSTAMP:20260401T090000Z
    #{recurrence_id}
    DTSTART;VALUE=DATE:#{stamp(moved_to)}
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
