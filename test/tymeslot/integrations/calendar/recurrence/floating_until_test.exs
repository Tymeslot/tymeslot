defmodule Tymeslot.Integrations.Calendar.Recurrence.FloatingUntilTest do
  @moduledoc """
  The end of a series whose times name no zone, written as an instant in UTC
  all the same: by some producers from the wall clock of the last occurrence,
  by others from its true instant. Whoever reads it takes the later of the
  two, and Tymeslot's own edits write the end without a zone.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar

  import Tymeslot.Test.ICalSeriesFixtures

  alias Tymeslot.Integrations.Calendar.CalDAV.SeriesTiming
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.FloatingTimes
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule

  @new_york "America/New_York"

  describe "place_until/2" do
    test "takes the wall clock where that is later, west of UTC" do
      assert RRule.place_until("FREQ=WEEKLY;UNTIL=20260511T100000Z;BYDAY=MO", @new_york) ==
               "FREQ=WEEKLY;UNTIL=20260511T140000Z;BYDAY=MO"
    end

    test "keeps the instant where that is later, east of UTC" do
      rule = "FREQ=WEEKLY;UNTIL=20260511T100000Z"
      assert RRule.place_until(rule, "Europe/Berlin") == rule
    end

    test "leaves every other end as it is" do
      for rule <- [
            "FREQ=WEEKLY;UNTIL=20260511T100000",
            "FREQ=WEEKLY;UNTIL=20260511",
            "FREQ=WEEKLY;UNTIL=20260511T235959Z",
            "FREQ=WEEKLY;UNTIL=soon",
            "FREQ=WEEKLY;COUNT=3"
          ] do
        assert RRule.place_until(rule, @new_york) == rule
      end
    end
  end

  # Mondays at 10:00 from 4 May to 1 June 2026, the end written from the wall
  # clock.
  @ended calendar("""
         BEGIN:VEVENT
         UID:shift@example.com
         DTSTAMP:20260101T090000Z
         DTSTART:20260504T100000
         DTEND:20260504T103000
         RRULE:FREQ=WEEKLY;UNTIL=20260601T100000Z
         SUMMARY:Shift
         END:VEVENT
         """)

  test "the last occurrence is part of the series for the sync and for its edits" do
    assert starts(@ended) == ~w(05-04 05-11 05-18 05-25 06-01)

    refute SeriesTiming.ends_before?(@ended, "20260601T100000", @new_york)
    assert SeriesTiming.ends_before?(@ended, "20260608T100000", @new_york)
  end

  test "a split leaves every occurrence in one half or the other" do
    assert {:ok, %{head: head, tail: tail}} =
             Series.split(@ended, "20260518T100000", %{summary: "Later"}, @new_york, :attendee)

    assert starts(head) == ~w(05-04 05-11)
    assert starts(tail) == ~w(05-18 05-25 06-01)
  end

  test "a move of the series takes its last occurrence along" do
    # 11:00 in New York on 18 May.
    later = %{start_time: ~U[2026-05-18 15:00:00Z], end_time: ~U[2026-05-18 15:30:00Z]}

    assert {:ok, moved} = Series.edit_master(@ended, "20260518T100000", later, @new_york)
    assert starts(moved) == ~w(05-04 05-11 05-18 05-25 06-01)
  end

  # Daily at 02:00: read as an instant, an end written as the last second of
  # the day in New York would take in the next one.
  test "an end the organiser picks is written without a zone and read as that day" do
    daily =
      calendar("""
      BEGIN:VEVENT
      UID:shift@example.com
      DTSTAMP:20260101T090000Z
      DTSTART:20260504T020000
      DTEND:20260504T023000
      RRULE:FREQ=DAILY
      SUMMARY:Shift
      END:VEVENT
      """)

    picked = RRule.build(%{freq: :daily, until: ~D[2026-05-06]}, timezone: @new_york)

    assert {:ok, ended} =
             Series.edit_master(daily, "20260504T020000", %{recurrence_rule: picked}, @new_york)

    assert ended =~ "UNTIL=20260506T235959\r\n"
    assert starts(ended) == ~w(05-04 05-05 05-06)
  end

  # The dates a sync reads the series on.
  defp starts(document) do
    {:ok, raw} = FloatingTimes.parse(document, @new_york)

    {:ok, events} =
      ICalNormaliser.expand_occurrences(raw, ~U[2026-05-01 00:00:00Z], ~U[2026-07-01 00:00:00Z])

    Enum.map(
      events,
      &(&1.start_time |> DateTime.shift_zone!(@new_york) |> Calendar.strftime("%m-%d"))
    )
  end
end
