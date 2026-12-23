defmodule Tymeslot.Integrations.Calendar.ICalNormaliser.FloatingTimes do
  @moduledoc """
  Where an event that names no zone takes place.

  A `DTSTART` with neither a `TZID` nor a `Z` is a floating time (RFC 5545
  §3.3.5): the same wall clock wherever it is read, so it only becomes an
  instant once somebody's clock is chosen. `ICalParser` reads it as if it
  were UTC and marks the event `floating`; every reader then places it here,
  on the clock of the calendar's owner, before the event is expanded or
  built.

  The zone an event is placed in stands as its own from then on
  (`:timezone`), as a `TZID` would: a series keeps its hour across a change
  of the clocks, its overrides are matched in it, and the cached row records
  it, which is where the writers (`ICalBuilder.Timing`) find it again.
  """

  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Timezones
  alias Tymeslot.Utils.DateTimeUtils

  @marker_keys [:all_day, :calendar_timezone, :fixed_dates, :floating_end]

  @doc """
  The keys an event carries only to be placed, for a consumer to drop before
  anything is stored.
  """
  @spec marker_keys() :: [atom()]
  def marker_keys, do: @marker_keys

  @doc """
  Places every floating event of `raw_events`, a batch as `ICalParser` emits
  it, in `zone`. With no zone, or one no database knows, the events keep the
  UTC reading.

  An event from midnight to midnight is a server's way of writing whole days,
  so it is marked `all_day` and left as it is: the reader takes its dates, and
  the days they block are the owner's.
  """
  @spec anchor([map()], String.t() | nil) :: [map()]
  def anchor(raw_events, zone), do: Enum.map(raw_events, &anchor_event(&1, zone))

  @doc """
  As `anchor/2` for the events of a published feed, where the zone the feed
  states for itself (`X-WR-TIMEZONE`) comes before `owner_zone`: whoever
  publishes a timetable writes it on the clock it is held by.
  """
  @spec anchor_feed([map()], String.t() | nil) :: [map()]
  def anchor_feed(raw_events, owner_zone),
    do: Enum.map(raw_events, &anchor_event(&1, stated_zone(&1, owner_zone)))

  @doc """
  The zone the document `raw` came in states for itself (`X-WR-TIMEZONE`), or
  else `reader_zone`.
  """
  @spec stated_zone(map(), String.t() | nil) :: String.t() | nil
  def stated_zone(raw, reader_zone), do: raw[:calendar_timezone] || reader_zone

  @doc """
  The events of a stored `document` as the sync read them into a row that
  records `zone` (`ICalParser.parse/1`, then `anchor/2`).
  """
  @spec parse(String.t(), String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def parse(document, zone) do
    with {:ok, events} <- ICalParser.parse(document), do: {:ok, anchor(events, zone)}
  end

  defp anchor_event(%{floating: true} = raw, zone) do
    if whole_days?(raw), do: Map.put(raw, :all_day, true), else: place(raw, zone)
  end

  defp anchor_event(raw, _zone), do: raw

  @doc """
  One event placed in `zone` when it is floating, whatever its hours, with
  the slots its `EXDATE` and `RDATE` lines name. Those take the form of its
  start (RFC 5545 §3.8.5.1); one written in a zone or in UTC all the same names
  its own instant, and keeps it. An `UNTIL` in UTC is read as
  `RRule.place_until/2` says.
  """
  @spec place(map(), String.t() | nil) :: map()
  def place(%{floating: true} = raw, zone),
    do: raw |> put_on_clock(zone) |> ICalParser.settle_end()

  def place(raw, _zone), do: raw

  defp put_on_clock(raw, zone) do
    if is_binary(zone) and Timezones.valid?(zone) do
      end_time =
        if Map.get(raw, :floating_end, true),
          do: on_clock(raw.end_time, zone),
          else: raw.end_time

      fixed = MapSet.new(raw[:fixed_dates] || [])
      place_date = &if(&1 in fixed, do: &1, else: on_clock(&1, zone))

      Map.merge(raw, %{
        start_time: on_clock(raw.start_time, zone),
        end_time: end_time,
        recurrence_rule: place_rule(raw[:recurrence_rule], zone),
        exdates: Enum.map(raw[:exdates] || [], place_date),
        rdates: Enum.map(raw[:rdates] || [], place_date),
        timezone: zone
      })
    else
      raw
    end
  end

  defp place_rule(nil, _zone), do: nil
  defp place_rule(rule, zone), do: RRule.place_until(rule, zone)

  # An event of no length at midnight is a moment, not a day.
  defp whole_days?(%{start_time: same, end_time: same}), do: false

  defp whole_days?(%{start_time: %DateTime{} = starts, end_time: %DateTime{} = ends} = raw),
    do: Map.get(raw, :floating_end, true) and midnight?(starts) and midnight?(ends)

  defp whole_days?(_raw), do: false

  defp midnight?(datetime), do: DateTime.to_time(datetime) == ~T[00:00:00]

  defp on_clock(%DateTime{} = read_as_utc, zone) do
    read_as_utc
    |> DateTime.to_date()
    |> DateTimeUtils.create_datetime_safe(DateTime.to_time(read_as_utc), zone)
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp on_clock(date, _zone), do: date
end
