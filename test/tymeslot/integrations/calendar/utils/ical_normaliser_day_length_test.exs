defmodule Tymeslot.Integrations.Calendar.ICalNormaliserDayLengthTest do
  @moduledoc """
  A synced series whose length is given in days (`DURATION:P1D`): each of its
  dates ends at the same time of day that many days later, also where the clocks
  change between (RFC 5545 §3.3.6). One that states its end lasts exactly as
  long on every date (§3.8.5.3).
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]
  import Tymeslot.Test.ICalSeriesFixtures

  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  # The clocks go forward in the night of 27 March 2027 in Berlin.
  setup do
    freeze_clock(~U[2027-01-15 12:00:00Z])
  end

  defp series(start, length, zone \\ "Europe/Berlin", definition \\ vtimezone()) do
    "DTSTART;TZID=#{zone}:#{start}"
    |> master()
    |> String.replace("DURATION:PT30M", length)
    |> String.replace("FREQ=WEEKLY", "FREQ=WEEKLY;COUNT=5")
    |> then(&calendar(definition <> &1))
  end

  # Each date's start and end on the clock in Berlin.
  defp shown(document) do
    for event <- normalised_events(document),
        do: {in_berlin(event.start_at), in_berlin(event.end_at)}
  end

  defp in_berlin(at), do: at |> DateTime.shift_zone!("Europe/Berlin") |> DateTime.to_naive()

  defp noon_to_noon(dates),
    do: for(date <- dates, do: {noon(date), noon(Date.add(date, 1))})

  defp noon(date), do: NaiveDateTime.new!(date, ~T[12:00:00])

  defp weekly_from(date), do: Enum.map(0..4, &Date.add(date, 7 * &1))

  test "keeps its end after a first date in the night the clocks change" do
    assert "20270327T120000" |> series("DURATION:P1D") |> shown() ==
             noon_to_noon(weekly_from(~D[2027-03-27]))
  end

  test "keeps its end on a later date in the night the clocks change" do
    assert "20270313T120000" |> series("DURATION:P1D") |> shown() ==
             noon_to_noon(weekly_from(~D[2027-03-13]))
  end

  test "is stored as JSON" do
    [event | _later] =
      "20270313T120000" |> series("DURATION:P1D") |> normalised_events()

    assert {:ok, _json} = Jason.encode(event.provider_metadata)
  end

  test "keeps its end in a time zone only its calendar knows" do
    document =
      series("20270313T120000", "DURATION:P1D", "Customized Time Zone", custom_vtimezone())

    assert shown(document) == noon_to_noon(weekly_from(~D[2027-03-13]))
  end

  test "counts the hours beside the days as elapsed time" do
    # A day on from 23:00 on the 26th is 23:00 on the 27th, and four hours of
    # elapsed time later the clock has skipped one.
    ends = "20270312T230000" |> series("DURATION:P1DT4H") |> shown() |> Enum.map(&elem(&1, 1))

    assert Enum.map(ends, &NaiveDateTime.to_time/1) ==
             [~T[03:00:00], ~T[03:00:00], ~T[04:00:00]] ++
               [~T[03:00:00], ~T[03:00:00]]
  end

  test "lasts exactly as long on every date when it states its end" do
    document = series("20270313T120000", "DTEND;TZID=Europe/Berlin:20270314T120000")

    lengths = for event <- normalised_events(document), do: event_hours(event)
    assert lengths == [24, 24, 24, 24, 24]
  end

  defp event_hours(event), do: DateTime.diff(event.end_at, event.start_at, :hour)

  test "a date still running where the range starts belongs to it" do
    # The date of 30 October lasts 25 hours, to noon, which is 11:00 UTC.
    event = %{
      start_time: DateTime.new!(~D[2027-10-02], ~T[12:00:00], "Europe/Berlin"),
      end_time: DateTime.new!(~D[2027-10-03], ~T[12:00:00], "Europe/Berlin"),
      nominal_length: {1, 0},
      recurrence_rule: "FREQ=WEEKLY"
    }

    range_end = ~U[2027-11-01 00:00:00Z]

    assert [%{end_time: finish}] =
             RecurrenceExpander.expand(event, ~U[2027-10-31 10:30:00Z], range_end)

    assert DateTime.compare(finish, ~U[2027-10-31 11:00:00Z]) == :eq
    assert RecurrenceExpander.expand(event, ~U[2027-10-31 11:00:00Z], range_end) == []
  end

  test "dates that overlap are all found where the range starts" do
    # Three weeks long and repeated weekly, so three are running on any day.
    event = %{
      start_time: ~U[2026-01-05 12:00:00Z],
      end_time: ~U[2026-01-26 12:00:00Z],
      nominal_length: {21, 0},
      recurrence_rule: "FREQ=WEEKLY"
    }

    found = RecurrenceExpander.expand(event, ~U[2027-06-01 00:00:00Z], ~U[2027-06-08 00:00:00Z])

    assert Enum.map(found, &DateTime.to_date(&1.start_time)) ==
             [~D[2027-05-17], ~D[2027-05-24], ~D[2027-05-31], ~D[2027-06-07]]
  end
end
