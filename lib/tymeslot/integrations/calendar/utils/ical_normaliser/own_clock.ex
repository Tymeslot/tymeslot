defmodule Tymeslot.Integrations.Calendar.ICalNormaliser.OwnClock do
  @moduledoc """
  Expands a series whose time zone only its calendar knows
  (`Tymeslot.Integrations.Calendar.VTimezone`).

  `RecurrenceExpander` steps a series on the wall clock of its start, in a zone
  of the time zone database. Such a series has none, so it is stepped on the
  clock its definition gives, and only then is each date converted by that
  definition: it keeps its time of day when the clocks change, and its weekday
  is the one there.

  ## Keys

  An occurrence is filed under its wall clock less the offset the zone had at
  the series' first start (`key/2`). As the wall clock alone would, that stays
  the same when the clocks change and tells the occurrences apart. It is also
  what most of them are filed under already, in a cache written by a version
  that counted such a series from its first start in UTC. The few it filed
  otherwise (`former_keys/3`) are handed over by `FormerUidQueries`.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander
  alias Tymeslot.Integrations.Calendar.VTimezone
  alias Tymeslot.Utils.DateTimeUtils.ICal

  @enforce_keys [:zone, :first, :offset]
  defstruct [:zone, :first, :offset]

  @type t :: %__MODULE__{zone: VTimezone.t(), first: DateTime.t(), offset: integer()}

  @type occurrence :: %{start: DateTime.t(), finish: DateTime.t(), wall: NaiveDateTime.t()}

  # Further than any zone is from UTC.
  @margin_days 1

  @doc "The clock of `raw`, or `nil` when it is in a known zone, or in none."
  @spec of(map()) :: t() | nil
  def of(%{vtimezone: %VTimezone{} = zone, start_time: %DateTime{} = first}) do
    offset = zone |> VTimezone.to_local(first) |> NaiveDateTime.diff(DateTime.to_naive(first))
    %__MODULE__{zone: zone, first: first, offset: offset}
  end

  def of(_raw), do: nil

  @doc """
  The occurrences of the series `raw` within `[range_start, range_end]`, in
  order and in UTC, without those it excludes.
  """
  @spec occurrences(t(), map(), DateTime.t(), DateTime.t()) :: [occurrence()]
  def occurrences(%__MODULE__{} = clock, raw, range_start, range_end) do
    length =
      raw[:nominal_length] || {0, DateTime.diff(finish(clock, raw[:end_time]), clock.first)}

    {days, instants} = Enum.split_with(raw[:exdates] || [], &is_struct(&1, Date))
    excluded = MapSet.new(instants, &DateTime.to_unix/1)
    from = DateTime.add(range_start, -@margin_days, :day)
    to = DateTime.add(range_end, @margin_days, :day)

    clock
    |> on_clock(raw, length)
    |> RecurrenceExpander.expand(from, to, exdates: days, rdates: listed(clock, raw))
    |> Enum.map(fn %{start_time: wall} -> occurrence(clock, DateTime.to_naive(wall), length) end)
    |> Enum.filter(&within?(&1, range_start, range_end))
    |> Enum.reject(&(DateTime.to_unix(&1.start) in excluded))
    |> Enum.dedup_by(& &1.start)
  end

  defp on_clock(clock, raw, length) do
    first = first(clock)

    %{
      start_time: first,
      end_time: first,
      nominal_length: length,
      recurrence_rule: rule_on_clock(clock, raw[:recurrence_rule])
    }
  end

  defp listed(clock, raw), do: Enum.map(raw[:rdates] || [], &on_wall(clock, &1))

  @doc "The first start of the series on its own clock, as if that were UTC."
  @spec first(t()) :: DateTime.t()
  def first(%__MODULE__{} = clock), do: on_wall(clock, clock.first)

  @doc "Midnight at the start of `date` on the clock, in UTC."
  @spec midnight(t(), Date.t()) :: DateTime.t()
  def midnight(%__MODULE__{zone: zone}, date),
    do: VTimezone.to_utc(zone, NaiveDateTime.new!(date, ~T[00:00:00]))

  @doc "The key of the occurrence at `wall` on the clock."
  @spec key(t(), NaiveDateTime.t()) :: String.t()
  def key(%__MODULE__{offset: offset}, wall), do: wall |> NaiveDateTime.add(-offset) |> stamp()

  @doc """
  The key of the occurrence the `RECURRENCE-ID` of `raw` names, or `nil` when
  it names no time.
  """
  @spec override_key(t(), map()) :: String.t() | nil
  def override_key(clock, raw) do
    written = String.trim(raw[:recurrence_id])

    case ICal.parse_ical_datetime(written) do
      {:ok, %NaiveDateTime{} = named} ->
        utc? = String.ends_with?(written, "Z")
        key(clock, named_wall(clock, named, utc?, raw[:recurrence_id_at]))

      _no_time ->
        nil
    end
  end

  # The wall clock as written, unless it is that of another zone.
  defp named_wall(clock, named, true, _at),
    do: VTimezone.to_local(clock.zone, DateTime.from_naive!(named, "Etc/UTC"))

  defp named_wall(clock, named, false, %DateTime{} = at) do
    if DateTime.compare(VTimezone.to_utc(clock.zone, named), at) == :eq,
      do: named,
      else: VTimezone.to_local(clock.zone, at)
  end

  defp named_wall(_clock, named, false, _no_zone), do: named

  @doc "The key of a date the series lists (`RDATE`)."
  @spec listed_key(t(), Date.t() | DateTime.t()) :: String.t()
  def listed_key(clock, listed), do: key(clock, clock |> on_wall(listed) |> DateTime.to_naive())

  @doc """
  The keys `occurrence` may have been filed under when such a series was counted
  in UTC from its first start, on the day in UTC that a rule named by its weekday
  or its day of the month.

  That start may have been read by another offset than the zone had then: by that
  of its first `STANDARD` or `DAYLIGHT` part, or by none when the zone was not
  found. And a date the series lists was filed by its instant. Either key can be
  another date's by now, so it comes with what the row filed under it holds.
  """
  @spec former_keys(t(), map(), occurrence()) :: [{String.t(), CalendarEvent.held()}]
  def former_keys(clock, raw, %{start: start, wall: wall}) do
    first = clock |> first() |> DateTime.to_naive()

    counted =
      for offset <- former_offsets(clock),
          read = NaiveDateTime.add(first, -offset),
          at <- Enum.uniq([NaiveDateTime.add(wall, -offset) | on_day(wall, first, read)]),
          do: {stamp(at), if(offset != clock.offset, do: {:series_start, utc(read)})}

    listed = if raw[:rdates] in [nil, []], do: [], else: [{stamp(start), {:start, start}}]
    own = key(clock, wall)

    Enum.reject(listed ++ counted, fn {key, _held} -> key == own end)
  end

  # A date with a time of its own is one the series lists, not of its rule.
  defp on_day(wall, first, read) do
    if NaiveDateTime.to_time(wall) == NaiveDateTime.to_time(first),
      do: [NaiveDateTime.new!(NaiveDateTime.to_date(wall), NaiveDateTime.to_time(read))],
      else: []
  end

  @doc """
  The keys of the start `at` by each offset that was read for it when such a
  series was counted in UTC.
  """
  @spec former_start_keys(t(), DateTime.t()) :: [String.t()]
  def former_start_keys(clock, at) do
    wall = VTimezone.to_local(clock.zone, at)
    for offset <- former_offsets(clock), do: wall |> NaiveDateTime.add(-offset) |> stamp()
  end

  defp former_offsets(clock), do: Enum.uniq([clock.offset | clock.zone.offsets] ++ [0])

  # The days are counted on the clock, and the seconds as elapsed time.
  defp occurrence(clock, wall, {days, seconds}) do
    finish = VTimezone.to_utc(clock.zone, NaiveDateTime.add(wall, days, :day))

    %{
      start: VTimezone.to_utc(clock.zone, wall),
      finish: DateTime.add(finish, seconds),
      wall: wall
    }
  end

  # As `RecurrenceExpander` takes one to be in its range.
  defp within?(%{start: start, finish: finish}, range_start, range_end) do
    not DateTime.after?(start, range_end) and
      (not DateTime.before?(start, range_start) or DateTime.after?(finish, range_start))
  end

  defp finish(_clock, %DateTime{} = finish), do: finish

  defp finish(clock, %Date{} = date), do: midnight(clock, date)

  defp finish(clock, nil), do: clock.first

  # The clock's wall time as if it were UTC, the zone the series is stepped in.
  defp on_wall(clock, %DateTime{} = at),
    do: clock.zone |> VTimezone.to_local(at) |> DateTime.from_naive!("Etc/UTC")

  defp on_wall(clock, %Date{} = date) do
    DateTime.new!(date, clock |> first() |> DateTime.to_time())
  end

  defp rule_on_clock(_clock, nil), do: nil

  defp rule_on_clock(clock, rule) do
    RRule.shift_until(rule, fn instant ->
      clock.zone |> VTimezone.to_local(instant) |> NaiveDateTime.to_iso8601(:basic)
    end)
  end

  defp utc(naive), do: DateTime.from_naive!(naive, "Etc/UTC")

  defp stamp(at), do: Calendar.strftime(at, "%Y%m%dT%H%M%S")
end
