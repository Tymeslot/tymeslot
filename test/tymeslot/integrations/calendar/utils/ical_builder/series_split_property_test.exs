defmodule Tymeslot.Integrations.Calendar.ICalBuilder.SeriesSplitPropertyTest do
  @moduledoc """
  Whatever a series repeats on, and at whichever occurrence of its rule it is
  split, its two halves show together what the series showed: the same
  occurrences, the moved ones where they were moved to and the excluded ones
  nowhere.

  Both sides of the comparison are read by the sync's own parser and
  normaliser, as the grid would show them. `SeriesSplitTest` pins what the
  halves themselves should say.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]
  import Tymeslot.Test.ICalSeriesFixtures

  alias Tymeslot.Integrations.Calendar.ICalBuilder.Series
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @zoned [{:zoned, "Europe/Berlin"}, {:zoned, "America/New_York"}]
  @weekdays ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]

  # The sync shows a year either side of today: the series below start up to
  # three months before this and run on across both changes of the clocks.
  setup do
    freeze_clock(~U[2027-01-15 12:00:00Z])
  end

  property "the two halves show the occurrences of the series, and no others" do
    check all(series <- series()) do
      %{slots: slots, split_at: split_at} = series
      document = document(series)

      assert {:ok, %{head: head, tail: tail}} =
               Series.split(document, Enum.at(slots, split_at), %{}, nil)

      shown = occurrences(document)
      halves = occurrences(head) ++ occurrences(tail)

      assert %{lost: shown -- halves, gained: halves -- shown} == %{lost: [], gained: []}
    end
  end

  property "a date listed beside the rule cannot start the second half" do
    check all(series <- series(), listed = slots(series) -- series.slots, listed != []) do
      document = document(series)

      assert Enum.reject(
               listed,
               &(Series.split(document, &1, %{}, nil) == {:error, :not_on_rule})
             ) ==
               []
    end
  end

  defp occurrences(document) do
    for event <- normalised_events(document),
        do: {event.start_at || event.start_date, event.end_at || event.end_date, event.summary}
  end

  # --- The document ---

  defp document(series) do
    calendar(vtimezone() <> master_of(series) <> Enum.map_join(series.moved, &moved(&1, series)))
  end

  defp master_of(%{form: form, start: start, length: length, rule: rule} = series) do
    """
    BEGIN:VEVENT
    UID:series@example.com
    DTSTAMP:20260101T090000Z
    #{date_line("DTSTART", start, form)}
    #{length_line(length, start, form)}RRULE:#{rule}
    #{listed("EXDATE", series.excluded, form)}#{listed("RDATE", series.added, form)}SUMMARY:Series
    END:VEVENT
    """
  end

  defp moved({slot, days}, %{form: form, length: length}) do
    start = slot |> wall() |> NaiveDateTime.add(days, :day) |> NaiveDateTime.add(minutes(form))

    """
    BEGIN:VEVENT
    UID:series@example.com
    DTSTAMP:20260101T090000Z
    #{stamped("RECURRENCE-ID", slot, form)}
    #{date_line("DTSTART", start, form)}
    #{length_line(length, start, form)}SUMMARY:Moved from #{slot}
    END:VEVENT
    """
  end

  # A date is only moved by whole days.
  defp minutes(:date), do: 0
  defp minutes(_timed), do: 45 * 60

  defp length_line(:none, _start, _form), do: ""
  defp length_line({:duration, _days, text}, _start, _form), do: "DURATION:#{text}\n"

  defp length_line({:end, days}, start, :date),
    do: date_line("DTEND", NaiveDateTime.add(start, days, :day), :date) <> "\n"

  defp length_line({:end, days}, start, form),
    do: date_line("DTEND", NaiveDateTime.add(start, days, :minute), form) <> "\n"

  defp listed(_name, [], _form), do: ""

  defp listed(name, slots, form),
    do: stamped(name, Enum.join(slots, z(form) <> ","), form) <> "\n"

  defp date_line(name, %NaiveDateTime{} = at, form), do: stamped(name, slot(at, form), form)

  defp stamped(name, value, :date), do: "#{name};VALUE=DATE:#{value}"
  defp stamped(name, value, {:zoned, zone}), do: "#{name};TZID=#{zone}:#{value}"
  defp stamped(name, value, form), do: "#{name}:#{value}#{z(form)}"

  defp z(:utc), do: "Z"
  defp z(_form), do: ""

  defp slot(at, :date), do: Calendar.strftime(at, "%Y%m%d")
  defp slot(at, _timed), do: Calendar.strftime(at, "%Y%m%dT%H%M%S")

  defp wall(<<_day::binary-size(8)>> = date), do: wall(date <> "T000000")

  defp wall(<<y::binary-size(4), m::binary-size(2), d::binary-size(2), "T", time::binary>>) do
    <<h::binary-size(2), min::binary-size(2), s::binary-size(2)>> = time
    NaiveDateTime.from_iso8601!("#{y}-#{m}-#{d}T#{h}:#{min}:#{s}")
  end

  # --- The series ---

  defp series do
    plain_series()
    |> filter(&match?([_first, _second | _more], slots(&1)))
    |> bind(&with_exceptions(&1, slots(&1)))
  end

  defp with_exceptions(plain, slots) do
    gen all(
          split_at <- integer(1..(length(slots) - 1)),
          excluded <- some_of(slots),
          added <- some_of(Enum.map(1..200, &later(plain, &1))),
          moved <- some_of(slots -- excluded),
          days <- integer(-9..9)
        ) do
      Map.merge(plain, %{
        slots: slots,
        split_at: split_at,
        excluded: excluded,
        added: added -- slots,
        moved: Enum.map(moved, &{&1, days})
      })
    end
  end

  # A series without exceptions.
  defp plain_series do
    gen all(
          form <- member_of([:utc, :date, :floating | @zoned]),
          day <- integer(0..90),
          quarter <- quarter(),
          start = NaiveDateTime.add(~N[2026-10-15 00:00:00], (day * 96 + quarter) * 15, :minute),
          length <- length_of(form),
          rule <- rule(form, start)
        ) do
      timing = %{form: form, start: start, length: length, rule: rule}
      Map.merge(timing, %{excluded: [], added: [], moved: []})
    end
  end

  # The quarter of the day a series starts at, often in the hours the clocks
  # skip or repeat.
  defp quarter, do: one_of([integer(0..95), integer(4..12)])

  # A slot some days into the series, whether the rule makes it or not.
  defp later(%{start: start, form: form}, days),
    do: start |> NaiveDateTime.add(days, :day) |> slot(form)

  defp some_of([]), do: constant([])

  defp some_of(values),
    do: values |> member_of() |> list_of(max_length: 4) |> map(&Enum.uniq/1)

  # The key of each occurrence, which the sync puts after the UID.
  defp slots(series) do
    for %{uid: "series@example.com_" <> slot} <- series |> document() |> normalised_events(),
        do: slot
  end

  defp length_of(:date),
    do: member_of([:none, {:end, 1}, {:end, 3}, {:duration, 2, "P2D"}])

  defp length_of(_timed),
    do:
      member_of([
        :none,
        {:end, 50},
        # Into the hours after midnight, when the clocks change.
        {:end, 300},
        {:end, 1450},
        {:duration, 0, "PT1H30M"},
        {:duration, 1, "PT36H"},
        {:duration, 1, "P1D"}
      ])

  defp rule(form, start) do
    gen all(
          repeats <- one_of([daily(), weekly(), monthly()]),
          interval <- member_of(["", "", ";INTERVAL=2", ";INTERVAL=3"]),
          week <- member_of(["", ";WKST=SU"]),
          ends <- one_of([constant(""), map(integer(2..40), &";COUNT=#{&1}"), until(form, start)]),
          rule = repeats <> interval <> week <> ends,
          # Any other series with a COUNT is refused rather than split.
          not (ends =~ "COUNT") or RecurrenceExpander.countable?(rule)
        ) do
      rule
    end
  end

  defp daily, do: member_of(["FREQ=DAILY", "FREQ=DAILY;BYDAY=MO,TU,WE,TH,FR"])

  defp weekly do
    gen all(days <- some_of(@weekdays)) do
      if days == [], do: "FREQ=WEEKLY", else: "FREQ=WEEKLY;BYDAY=" <> Enum.join(days, ",")
    end
  end

  defp monthly do
    member_of([
      "FREQ=MONTHLY",
      "FREQ=MONTHLY;BYDAY=2MO",
      "FREQ=MONTHLY;BYDAY=-1FR",
      "FREQ=MONTHLY;BYMONTHDAY=1,15"
    ])
  end

  # The end takes the form of the start, in UTC for one in a zone.
  defp until(form, start) do
    map(integer(20..300), fn days ->
      last = NaiveDateTime.add(start, days, :day)
      ";UNTIL=" <> slot(last, form) <> if(form in [:date, :floating], do: "", else: "Z")
    end)
  end
end
