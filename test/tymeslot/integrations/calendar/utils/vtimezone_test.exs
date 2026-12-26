defmodule Tymeslot.Integrations.Calendar.VTimezoneTest do
  use ExUnit.Case, async: true
  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.VTimezone
  alias Tymeslot.Utils.DateTimeUtils

  @european_summer "FREQ=YEARLY;BYDAY=-1SU;BYMONTH=3"
  @european_winter "FREQ=YEARLY;BYDAY=-1SU;BYMONTH=10"

  # Each as the zone of the database it describes, and its parts.
  @known [
    {"Europe/Berlin",
     [
       {"DAYLIGHT", "19810329T020000", "+0100", "+0200", @european_summer},
       {"STANDARD", "19961027T030000", "+0200", "+0100", @european_winter}
     ]},
    {"America/New_York",
     [
       {"STANDARD", "20071104T020000", "-0400", "-0500", "FREQ=YEARLY;BYDAY=1SU;BYMONTH=11"},
       {"DAYLIGHT", "20070311T020000", "-0500", "-0400",
        "FREQ=YEARLY;BYMONTH=3;BYDAY=SU;BYMONTHDAY=8,9,10,11,12,13,14"}
     ]},
    {"Australia/Sydney",
     [
       {"STANDARD", "20080406T030000", "+1100", "+1000",
        "FREQ=YEARLY;BYDAY=SU;BYSETPOS=1;BYMONTH=4"},
       {"DAYLIGHT", "20081005T020000", "+1000", "+1100", "FREQ=YEARLY;BYDAY=1SU;BYMONTH=10"}
     ]},
    {"Asia/Kolkata", [{"STANDARD", "19700101T000000", "+0530", "+0530", nil}]}
  ]

  for {name, parts} <- @known do
    test "reads #{name}'s rules as the database has them, at every change of the clock too" do
      zone = zone(unquote(Macro.escape(parts)))
      assert zone.readable?

      for days <- 0..1_500, minutes <- [0, 90, 120, 150, 180, 720] do
        wall =
          ~N[2024-01-01 00:00:00]
          |> NaiveDateTime.add(days, :day)
          |> NaiveDateTime.add(minutes, :minute)

        {:ok, local} =
          DateTimeUtils.resolve_local(
            NaiveDateTime.to_date(wall),
            NaiveDateTime.to_time(wall),
            unquote(name)
          )

        instant = local |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)

        assert {wall, VTimezone.to_utc(zone, wall)} == {wall, instant}

        assert VTimezone.to_local(zone, instant) ==
                 local |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
      end
    end
  end

  describe "parse/1" do
    test "keys the map by the sanitised TZID and leaves out a definition without any offset" do
      parsed =
        VTimezone.parse(
          definition(" 1", [{"STANDARD", "16010101T030000", nil, "+0100", nil}]) <>
            definition("Broken", [{"STANDARD", "16010101T030000", nil, nil, @european_winter}])
        )

      assert Map.keys(parsed) == ["1"]
    end

    test "finds a name that is folded over two lines and has a comma escaped" do
      content = definition("Amsterdam\\, \n Berlin", [{"STANDARD", nil, nil, "+0100", nil}])
      assert %{"Amsterdam, Berlin" => zone} = VTimezone.parse(content)
      assert zone.readable?
    end

    test "reads lines that end in CRLF as it does those that end in LF" do
      [{_name, berlin} | _known] = @known
      content = definition("Test", berlin)

      assert %{"Test" => %{readable?: true}} = zones = VTimezone.parse(content)
      assert content |> String.replace("\n", "\r\n") |> VTimezone.parse() == zones
    end

    test "starts a definition at a line of its own only" do
      [{_name, berlin} | _known] = @known
      content = "X-NOTE:BEGIN:VTIMEZONE\nTZID:Note\n" <> definition("Test", berlin)

      assert content |> VTimezone.parse() |> Map.keys() == ["Test"]
    end

    test "passes over definitions never closed, and reads the others" do
      [{_name, berlin} | _known] = @known

      content = fn unclosed ->
        definition("Before", berlin) <>
          String.duplicate("BEGIN:VTIMEZONE\nTZID:Unclosed\n", unclosed) <>
          definition("After", berlin)
      end

      zones = VTimezone.parse(content.(5_000))
      assert Map.keys(zones) == ["After", "Before"]
      assert Enum.all?(zones, fn {_name, zone} -> zone == zone(berlin) end)

      assert_cost_grows_with_size(content)
    end

    test "passes over parts never closed, and reads the others" do
      [{_name, berlin} | _known] = @known

      content = fn unclosed ->
        parts = String.duplicate("BEGIN:STANDARD\nTZOFFSETTO:+0900\n", unclosed)
        "Test" |> definition(berlin) |> String.replace("TZID:Test\n", "TZID:Test\n" <> parts)
      end

      assert VTimezone.parse(content.(5_000)) == %{"Test" => zone(berlin)}
      assert_cost_grows_with_size(content)
    end

    # Ten times as many cost about ten times as much, where searching the rest of
    # the text for the end of each would cost a hundred times as much.
    defp assert_cost_grows_with_size(content) do
      [few, many] = Enum.map([500, 5_000], content)

      assert reductions(fn -> VTimezone.parse(many) end) <
               30 * reductions(fn -> VTimezone.parse(few) end)
    end
  end

  test "a zone without a DAYLIGHT part has one offset all year" do
    zone = zone([{"STANDARD", "19700101T000000", "+0200", "+0200", nil}])

    assert VTimezone.to_utc(zone, ~N[2025-07-01 10:00:00]) == ~U[2025-07-01 08:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2025-01-01 10:00:00]) == ~U[2025-01-01 08:00:00Z]
  end

  test "a zone with several parts of a kind is read by those of the year in question" do
    zone =
      zone([
        {"DAYLIGHT", "19870405T020000", "-0500", "-0400",
         "FREQ=YEARLY;BYDAY=1SU;BYMONTH=4;UNTIL=20060402T070000Z"},
        {"DAYLIGHT", "20070311T020000", "-0500", "-0400", "FREQ=YEARLY;BYDAY=2SU;BYMONTH=3"},
        {"STANDARD", "19671029T020000", "-0400", "-0500",
         "FREQ=YEARLY;BYDAY=-1SU;BYMONTH=10;UNTIL=20061029T060000Z"},
        {"STANDARD", "20071104T020000", "-0400", "-0500", "FREQ=YEARLY;BYDAY=1SU;BYMONTH=11"}
      ])

    assert zone.readable?
    assert VTimezone.to_utc(zone, ~N[2005-03-20 10:00:00]) == ~U[2005-03-20 15:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2026-03-20 10:00:00]) == ~U[2026-03-20 14:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2026-10-28 10:00:00]) == ~U[2026-10-28 14:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2026-11-02 10:00:00]) == ~U[2026-11-02 15:00:00Z]
  end

  test "a zone that lists its changes one by one follows the last of them" do
    content = """
    BEGIN:VTIMEZONE
    TZID:Listed
    BEGIN:STANDARD
    DTSTART:20251026T030000
    RDATE:20261025T030000,20271031T030000
    TZOFFSETFROM:+0200
    TZOFFSETTO:+0100
    END:STANDARD
    BEGIN:DAYLIGHT
    DTSTART:20260329T020000
    RDATE:20270328T020000
    TZOFFSETFROM:+0100
    TZOFFSETTO:+0200
    END:DAYLIGHT
    END:VTIMEZONE
    """

    %{"Listed" => zone} = VTimezone.parse(content)

    assert zone.readable?
    assert VTimezone.to_utc(zone, ~N[2026-07-01 10:00:00]) == ~U[2026-07-01 08:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2026-12-01 10:00:00]) == ~U[2026-12-01 09:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2031-07-01 10:00:00]) == ~U[2031-07-01 09:00:00Z]
  end

  test "a rule that has ended leaves its last offset in force" do
    zone =
      zone([
        {"DAYLIGHT", "19810329T020000", "+0300", "+0400",
         @european_summer <> ";UNTIL=20110327T000000Z"},
        {"STANDARD", "19961027T030000", "+0400", "+0300",
         @european_winter <> ";UNTIL=20101031T000000Z"}
      ])

    assert VTimezone.to_utc(zone, ~N[2010-12-10 10:00:00]) == ~U[2010-12-10 07:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2026-01-10 10:00:00]) == ~U[2026-01-10 06:00:00Z]
  end

  test "a zone whose rules all ended long ago has its standard offset" do
    zone =
      zone([
        {"DAYLIGHT", "19160521T020000", "+0000", "+0100",
         @european_summer <> ";UNTIL=19390416T020000Z"},
        {"STANDARD", "19161001T030000", "+0100", "+0000",
         @european_winter <> ";UNTIL=19391119T020000Z"}
      ])

    assert zone.readable?
    assert offset_at(zone, ~N[2026-07-01 10:00:00]) == 0
  end

  test "a time before the first part comes into force is read by the first yearly rules" do
    zone =
      zone([
        {"DAYLIGHT", "20260329T020000", "+0100", "+0200", @european_summer},
        {"STANDARD", "20261025T030000", "+0200", "+0100", @european_winter}
      ])

    assert VTimezone.to_utc(zone, ~N[2026-01-15 10:00:00]) == ~U[2026-01-15 09:00:00Z]
    assert VTimezone.to_utc(zone, ~N[2025-07-15 10:00:00]) == ~U[2025-07-15 08:00:00Z]
  end

  test "a definition whose changes cannot be read keeps the standard offset and says so" do
    summer = {"DAYLIGHT", "19810329T020000", "+0100", "+0200", @european_summer}

    for unreadable <- [
          {"STANDARD", "19961027T030000", "+0200", "+0100", "FREQ=YEARLY;BYWEEKNO=43"},
          {"STANDARD", "19961027T030000", "+0200", "+0100", "FREQ=YEARLY;BYDAY=SU"},
          {"STANDARD", "19961027T030000", "+0200", "+0100", "FREQ=MONTHLY"},
          {"STANDARD", nil, "+0200", "+0100", nil}
        ] do
      zone = zone([summer, unreadable])

      refute zone.readable?
      assert VTimezone.to_utc(zone, ~N[2026-07-01 10:00:00]) == ~U[2026-07-01 09:00:00Z]
    end
  end

  describe "a definition of any length" do
    test "costs the same to convert a time by" do
      [{_name, berlin} | _known] = @known
      long = zone(List.flatten(List.duplicate(berlin, 20)))
      assert long.readable?

      assert cost_of_converting(long) < 2 * cost_of_converting(zone(berlin))
    end

    test "is not followed when it makes more changes than any zone has" do
      [{_name, berlin} | _known] = @known
      refute zone(List.flatten(List.duplicate(berlin, 31))).readable?

      dates = for n <- 1..5_001, do: {"DAYLIGHT", "2026#{day(n)}T020000", "+0100", "+0200", nil}
      refute zone([{"STANDARD", "19700101T000000", "+0100", "+0100", nil} | dates]).readable?

      # Rules of as many offsets, each of which could be the first in force.
      offsets =
        for n <- 1..60,
            do: {"STANDARD", "20600101T030000", "+0200", "+00#{n + 9}", @european_winter}

      refute zone(offsets).readable?
    end

    test "is followed by the rules of its year when it lists a pair for every year" do
      zone =
        zone(
          for year <- 1970..2069,
              {kind, start, from, to, rule} <- [
                {"DAYLIGHT", "0325T020000", "+0100", "+0200", @european_summer},
                {"STANDARD", "1025T030000", "+0200", "+0100", @european_winter}
              ],
              do: {kind, "#{year}#{start}", from, to, rule <> ";UNTIL=#{year}1231T235959Z"}
        )

      assert zone.readable?

      for year <- [1975, 2006, 2026, 2060] do
        assert offset_at(zone, NaiveDateTime.new!(year, 7, 1, 10, 0, 0)) == 7_200
        assert offset_at(zone, NaiveDateTime.new!(year, 12, 1, 10, 0, 0)) == 3_600
      end
    end

    # As programs built on libical export it.
    test "is followed when it holds all that a zone went through" do
      past =
        for year <- 1916..1969,
            {kind, start, from, to, rule} <- [
              {"DAYLIGHT", "0521T020000", "+0000", "+0100", "FREQ=YEARLY;BYDAY=3SU;BYMONTH=5"},
              {"STANDARD", "1001T030000", "+0100", "+0000", "FREQ=YEARLY;BYDAY=1SU;BYMONTH=10"}
            ],
            do: {kind, "#{year}#{start}", from, to, rule <> ";UNTIL=#{year}1231T235959Z"}

      now = [
        {"STANDARD", "18471201T000115", "-000115", "+0000", nil},
        {"DAYLIGHT", "19810329T010000", "+0000", "+0100", @european_summer},
        {"STANDARD", "19961027T020000", "+0100", "+0000", @european_winter}
      ]

      zone = zone(past ++ now)

      assert zone.readable?
      assert offset_at(zone, ~N[2026-07-01 10:00:00]) == 3_600
      assert offset_at(zone, ~N[2026-12-01 10:00:00]) == 0
    end

    test "is followed for the first zones of a document alone" do
      [{_name, berlin} | _known] = @known
      zones = 1..60 |> Enum.map_join(&definition("Zone #{&1}", berlin)) |> VTimezone.parse()

      assert map_size(zones) == 60
      assert Enum.count(zones, fn {_name, zone} -> zone.readable? end) == 50
      assert Enum.all?(zones, fn {_name, zone} -> zone.standard == 3600 end)
    end
  end

  test "an offset of a day or more cannot be read" do
    zone =
      zone([
        {"STANDARD", "19700101T000000", "+0100", "+0100", nil},
        {"DAYLIGHT", "20260329T020000", "+0100", "+2400", nil}
      ])

    refute zone.readable?
  end

  test "a zone the database knows is left to it" do
    assert VTimezone.parse(definition("Europe/Berlin", elem(hd(@known), 1))) == %{}
  end

  test "the last year of the calendar can be converted" do
    [{_name, berlin} | _known] = @known
    zone = zone(berlin)
    assert %DateTime{} = VTimezone.to_utc(zone, ~N[9999-12-31 10:00:00])
  end

  defp offset_at(zone, wall),
    do: NaiveDateTime.diff(wall, DateTime.to_naive(VTimezone.to_utc(zone, wall)))

  defp day(n), do: ~D[2026-01-01] |> Date.add(rem(n, 300)) |> Calendar.strftime("%m%d")

  defp cost_of_converting(zone) do
    reductions(fn ->
      for n <- 1..1_000,
          do: VTimezone.to_utc(zone, NaiveDateTime.add(~N[2026-01-01 10:00:00], n, :day))
    end)
  end

  # What `fun` costs, which does not depend on how busy the machine is.
  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end

  defp zone(parts) do
    %{"Test" => zone} = VTimezone.parse(definition("Test", parts))
    zone
  end

  defp definition(name, parts) do
    lines =
      for {kind, start, from, to, rule} <- parts do
        [
          "BEGIN:#{kind}",
          start && "DTSTART:#{start}",
          from && "TZOFFSETFROM:#{from}",
          to && "TZOFFSETTO:#{to}",
          rule && "RRULE:#{rule}",
          "END:#{kind}"
        ]
      end

    ["BEGIN:VTIMEZONE", "TZID:#{name}", lines, "END:VTIMEZONE", ""]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end
end
