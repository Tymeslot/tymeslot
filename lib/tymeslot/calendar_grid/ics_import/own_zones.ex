defmodule Tymeslot.CalendarGrid.IcsImport.OwnZones do
  @moduledoc """
  Puts the events of an `.ics` file that are in a time zone only the file
  defines (`Tymeslot.Integrations.Calendar.VTimezone`) in one a calendar can be
  written in. Part of `Tymeslot.CalendarGrid.IcsImport`.

  A calendar is only ever given a zone of the time zone database, and a series
  written in any other, or in UTC, would be an hour off once the clocks change.
  So the event takes a zone whose clock shows the same time, the importing
  user's own if it does. Without one, a single event is written at its instant,
  which the definition gives, and a series is left out. So is an event whose
  zone cannot be read at all: its time would be a guess.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.VTimezone
  alias Tymeslot.Timezones.WindowsZones

  # A file is written by one or two programs, each with a zone or two. More are
  # not looked for, as comparing one with every known zone takes a while.
  @max_zones 20

  # How long two clocks have to agree, in days: from a year ago, since a
  # definition often gives today's rules alone, and into the years a series is
  # shown for.
  @days_before 365
  @days_after 3 * 365

  @doc """
  `raw_events`, as `ICalParser` reads them, in known zones, and how many are
  left out. `zone` is the importing user's.
  """
  @spec settle([map()], String.t()) :: {[map()], non_neg_integer()}
  def settle(raw_events, zone) do
    known = known_zones(raw_events, zone)
    settled = raw_events |> Enum.map(&settle_event(&1, known)) |> Enum.reject(&is_nil/1)

    {settled, length(raw_events) - length(settled)}
  end

  defp settle_event(%{zone_gap: gap}, _known) when is_binary(gap), do: nil

  defp settle_event(%{vtimezone: %VTimezone{} = own} = raw, known) do
    case known[own] do
      nil -> if on_a_clock?(raw), do: nil, else: raw
      zone -> %{raw | timezone: zone, vtimezone: nil}
    end
  end

  defp settle_event(raw, _known), do: raw

  # A date listed with its time is an instant. A rule needs a clock to follow, and
  # so does a listed day.
  defp on_a_clock?(raw) do
    Expansion.series?(raw) and
      (raw[:recurrence_rule] not in [nil, ""] or
         Enum.any?(raw[:rdates] || [], &is_struct(&1, Date)))
  end

  defp known_zones(raw_events, zone) do
    raw_events
    |> Enum.map(& &1[:vtimezone])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.take(@max_zones)
    |> Map.new(&{&1, known_zone(&1, zone)})
  end

  defp known_zone(own, zone) do
    today = Clock.utc_today()
    days = Enum.map(-@days_before..@days_after, &DateTime.new!(Date.add(today, &1), ~T[12:00:00]))

    Enum.find([zone | WindowsZones.iana_zones()], fn candidate ->
      Enum.all?(days, &(VTimezone.to_local(own, &1) == on_clock(&1, candidate)))
    end)
  end

  defp on_clock(at, zone), do: at |> DateTime.shift_zone!(zone) |> DateTime.to_naive()
end
