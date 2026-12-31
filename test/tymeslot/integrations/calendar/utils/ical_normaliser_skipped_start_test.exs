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

  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series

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

  test "repeats at the time written on a date it lists without one" do
    assert ~N[2027-04-01 02:30:00] in starts(
             "DTSTART;TZID=Europe/Berlin:20270328T023000",
             "RDATE;VALUE=DATE:20270401\n"
           )
  end

  # A version that repeated such a series at 03:00 filed its dates, and named
  # the ones changed or cancelled here, by that time.
  describe "a series read by the time its first date shows at" do
    @first "DTSTART;TZID=Europe/Berlin:20270328T023000"

    defp series(extra, override \\ "", dtstart \\ @first),
      do: calendar(vtimezone() <> master(dtstart, extra) <> override)

    defp key(stamp), do: "weekly-sync@example.com_" <> stamp

    test "hands over what was kept by that time" do
      events = normalised(series(""))

      assert events[key("20270404T023000")].former_uids == [{key("20270404T030000"), nil}]
      assert events[key("20270328T030000")].former_uids == []
    end

    test "does so on the date before when the skipped hour ends at midnight" do
      events = normalised(series("", "", "DTSTART;TZID=America/Nuuk:20270327T233000"))

      assert events[key("20270403T233000")].former_uids == [{key("20270404T000000"), nil}]
    end

    test "hands nothing over in a series whose first start exists" do
      events = normalised(series("", "", "DTSTART;TZID=Europe/Berlin:20270321T023000"))
      assert Enum.reject(Map.values(events), &(&1.former_uids == [])) == []
    end

    test "leaves out a date cancelled by that time" do
      events = normalised(series("EXDATE;TZID=Europe/Berlin:20270404T030000\n"))

      refute Map.has_key?(events, key("20270404T023000"))
      assert Map.has_key?(events, key("20270411T023000"))
    end

    test "shows a date changed by that time once" do
      changed = override("RECURRENCE-ID;TZID=Europe/Berlin:20270404T030000", "Changed")
      events = normalised(series("", changed))

      assert %{summary: "Changed"} = event = events[key("20270404T023000")]
      assert event.former_uids == [{key("20270404T030000"), nil}]
      refute Map.has_key?(events, key("20270404T030000"))
    end

    # The date cancelled is 18 April, and the one changed 25 April, to 15:00 on
    # another day.
    defp old_document do
      series(
        "EXDATE;TZID=Europe/Berlin:20270418T030000\n",
        override("RECURRENCE-ID;TZID=Europe/Berlin:20270425T030000", "Changed")
      )
    end

    # A row that no sync has read again since names the date by the old time.
    for named <- ["20270425T023000", "20270425T030000"] do
      test "changes that date again in place, named #{named}" do
        assert {:ok, document} =
                 Series.put_override(old_document(), unquote(named), %{summary: "Again"}, nil)

        assert length(vevents(document)) == 2
        assert %{summary: "Again"} = normalised(document)[key("20270425T023000")]
      end

      test "cancels that date, named #{named}" do
        assert {:ok, document} = Series.exclude_occurrence(old_document(), unquote(named), nil)

        assert [_master] = vevents(document)
        refute Map.has_key?(normalised(document), key("20270425T023000"))
      end

      test "renames every date from that one without moving it, named #{named}" do
        # 15:00 on 1 January 2026 in Berlin, where the changed date is.
        changes = %{
          summary: "Renamed",
          start_time: ~U[2026-01-01 14:00:00Z],
          end_time: ~U[2026-01-01 14:30:00Z]
        }

        assert {:ok, document} = Series.edit_master(old_document(), unquote(named), changes, nil)
        assert @first in lines(document)
      end
    end

    test "keeps its cancelled and changed dates when split" do
      assert {:ok, %{tail: tail}} =
               Series.split(old_document(), "20270411T023000", %{summary: "Renamed"}, nil)

      keys = tail |> normalised() |> Map.keys() |> Enum.map(&String.slice(&1, -15..-1//1))

      assert "20270411T023000" in keys
      refute "20270418T023000" in keys
      assert Enum.filter(keys, &String.starts_with?(&1, "20270425")) == ["20270425T023000"]
    end

    test "keeps them when every date is moved" do
      # From 02:30 to 10:00 on 4 April.
      changes = %{start_time: ~U[2027-04-04 08:00:00Z], end_time: ~U[2027-04-04 08:30:00Z]}

      assert {:ok, document} =
               Series.edit_master(old_document(), "20270404T023000", changes, nil)

      assert "EXDATE;TZID=Europe/Berlin:20270418T100000" in lines(document)
      assert "RECURRENCE-ID;TZID=Europe/Berlin:20270425T100000" in lines(document)
    end
  end
end
