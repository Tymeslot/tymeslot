defmodule Tymeslot.Integrations.Calendar.ICalNormaliserOwnClockTest do
  @moduledoc """
  A series in a time zone only its calendar knows takes place when it would in
  the zone of the database that has the same rules, both in the cache and in the
  live read, and keeps one identity through every change of the clocks.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations

  import ExUnit.CaptureLog

  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Test.ICalSeriesFixtures

  @range {~U[2025-06-01 00:00:00Z], ~U[2027-06-01 00:00:00Z]}

  # Each from a winter or summer start, over at least one change of the clocks.
  @series %{
    "keeps its time of day when the clocks change" => ["20260112T100000", "RRULE:FREQ=WEEKLY"],
    "is on its weekday though that is another day in UTC" => [
      "20260608T003000",
      "RRULE:FREQ=WEEKLY;BYDAY=MO,TH"
    ],
    "is on its day of the month though that is another day in UTC" => [
      "20260701T003000",
      "RRULE:FREQ=MONTHLY;BYMONTHDAY=1"
    ],
    "leaves out the dates it excludes, however they are written" => [
      "20260112T100000",
      "RRULE:FREQ=WEEKLY",
      "EXDATE;TZID=ZONE:20260601T100000,20260112T100000",
      "EXDATE:20260608T080000Z",
      "EXDATE;VALUE=DATE:20260615"
    ],
    "is on the dates it lists beside its rule's" => [
      "20260112T100000",
      "RRULE:FREQ=WEEKLY;COUNT=3",
      "RDATE;TZID=ZONE:20260602T140000,20260604T100000",
      "RDATE:20260605T080000Z"
    ],
    "is on the dates it lists alone" => [
      "20260112T100000",
      "RDATE;TZID=ZONE:20260602T140000,20261202T140000"
    ],
    "ends with the last date its rule reaches, in UTC" => [
      "20260112T100000",
      "RRULE:FREQ=WEEKLY;UNTIL=20260601T080000Z"
    ],
    "ends with the last date its rule reaches, on its clock" => [
      "20260112T100000",
      "RRULE:FREQ=WEEKLY;UNTIL=20260601T100000"
    ],
    "ends after as many dates as its rule counts" => [
      "20260112T100000",
      "RRULE:FREQ=WEEKLY;COUNT=20"
    ],
    "is placed at an hour that a change of the clocks skips or repeats" => [
      "20260112T023000",
      "RRULE:FREQ=DAILY",
      "EXDATE;TZID=ZONE:20270328T023000"
    ]
  }

  for {behaviour, [start | lines]} <- @series do
    test "a series #{behaviour}" do
      document = &document(&1, [series(unquote(start), unquote(lines))])

      assert [_first, _second | _more] = expected = cached(document.(:known))
      assert cached(document.(:own)) == expected
      assert live(document.(:own)) == live(document.(:known))
    end
  end

  for {form, slot} <- [
        {"on the clock of the series", "RECURRENCE-ID;TZID=ZONE:20260601T100000"},
        {"in UTC", "RECURRENCE-ID:20260601T080000Z"},
        {"in another zone", "RECURRENCE-ID;TZID=Europe/London:20260601T090000"}
      ] do
    test "a changed date named #{form} replaces the original one" do
      changed = [
        "BEGIN:VEVENT",
        "UID:weekly@example.com",
        unquote(slot),
        "DTSTART;TZID=ZONE:20260602T150000",
        "DTEND;TZID=ZONE:20260602T160000",
        "SUMMARY:Moved",
        "END:VEVENT"
      ]

      own = document(:own, [series("20260112T100000", ["RRULE:FREQ=WEEKLY"]), changed])

      for starts <- [cached(own), live(own)] do
        days = Enum.map(starts, &elem(&1, 0))
        assert ~U[2026-06-02 13:00:00Z] in days
        refute ~U[2026-06-01 08:00:00Z] in days
        refute ~U[2026-06-01 09:00:00Z] in days
        assert ~U[2026-06-08 08:00:00Z] in days
      end
    end
  end

  test "an occurrence is filed under one uid whatever the clocks do" do
    uids =
      :own
      |> document([series("20260112T100000", ["RRULE:FREQ=WEEKLY;COUNT=20"])])
      |> events()
      |> Enum.map(& &1.uid)

    assert uids == Enum.uniq(uids)
    assert Enum.all?(uids, &String.ends_with?(&1, "T090000"))
  end

  test "what is stored of a series is JSON, and names the keys of the dates it lists" do
    [event | _later] =
      :own
      |> document([
        series("20260112T100000", ["RDATE;TZID=ZONE:20260602T140000,20261202T140000"])
      ])
      |> events()

    assert %{"rdate_keys" => ["20260602T130000", "20261202T130000"]} =
             event.provider_metadata |> Jason.encode!() |> Jason.decode!()
  end

  describe "a zone that cannot be read" do
    test "leaves the event at its standard time, and is logged once" do
      zone =
        String.replace(
          ICalSeriesFixtures.custom_vtimezone(),
          "BYMONTH=3;BYDAY=-1SU",
          "BYWEEKNO=13"
        )

      changed = series(soon("100000"), ["RECURRENCE-ID;TZID=ZONE:#{soon("100000")}"])

      document =
        document(zone, "Customized Time Zone", [
          series(soon("100000"), ["RRULE:FREQ=WEEKLY"]),
          changed
        ])

      {events, log} = with_log(fn -> events(document) end)

      assert log =~ "Calendar event placed without its time zone"
      assert length(String.split(log, "placed without its time zone")) == 2
      assert Enum.all?(events, &(DateTime.to_time(&1.start_at) == ~T[09:00:00]))
    end

    test "is logged for a zone the document does not define, but not for an event long over" do
      one_off = &document("", "Nowhere", [series(&1, [])])

      assert capture_log(fn -> events(one_off.(soon("100000"))) end) =~
               "placed without its time zone"

      refute capture_log(fn -> events(one_off.("20200101T100000")) end) =~
               "placed without its time zone"
    end
  end

  defp soon(time),
    do: "#{Date.utc_today() |> Date.add(3) |> Date.to_iso8601(:basic)}T#{time}"

  defp series(start, lines) do
    ["BEGIN:VEVENT", "UID:weekly@example.com", "DTSTART;TZID=ZONE:#{start}", "DURATION:PT1H"] ++
      lines ++ ["SUMMARY:Weekly", "END:VEVENT"]
  end

  defp document(:known, events),
    do: document(ICalSeriesFixtures.vtimezone(), "Europe/Berlin", events)

  defp document(:own, events),
    do: document(ICalSeriesFixtures.custom_vtimezone(), "Customized Time Zone", events)

  defp document(zone, name, events) do
    body = events |> List.flatten() |> Enum.map_join(&(String.replace(&1, "ZONE", name) <> "\n"))
    ICalSeriesFixtures.calendar(zone <> body)
  end

  defp events(document) do
    {:ok, raws} = EventProcessor.parse_ical_events(document)

    context = %{
      calendar_integration_id: 1,
      provider_calendar_id: "/cal/",
      synced_at: ~U[2026-01-01 00:00:00Z],
      expansion_range: @range
    }

    {:ok, events} = ICalNormaliser.normalise_events(raws, context, :caldav)
    events
  end

  defp cached(document), do: document |> events() |> times(:start_at, :end_at)

  defp live(document) do
    {:ok, raws} = EventProcessor.parse_ical_events(document)
    {from, to} = @range
    {:ok, events} = ICalNormaliser.expand_occurrences(raws, from, to)
    times(events, :start_time, :end_time)
  end

  defp times(events, from, to) do
    events
    |> Enum.map(
      &{DateTime.truncate(Map.fetch!(&1, from), :second),
       DateTime.truncate(Map.fetch!(&1, to), :second)}
    )
    |> Enum.sort()
  end
end
