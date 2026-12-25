defmodule Tymeslot.Integrations.Calendar.VTimezone do
  @moduledoc """
  A clock a calendar defines itself: the `VTIMEZONE` components (RFC 5545
  §3.6.5) of raw iCalendar text, for the `TZID`s no time zone database knows.

  Some calendar clients, notably Microsoft Outlook exporting to CalDAV, name a
  zone in a way of their own (`Customized Time Zone`, a bare numeric `1`, …)
  and, as the RFC requires, define it in the document. The iCal parser turns to
  this module only for a `TZID` the configured time zone database cannot
  resolve, so genuine IANA zones always win.

  ## How a definition is read

  A definition is a list of `STANDARD` and `DAYLIGHT` parts, each an offset
  that comes into force on its `DTSTART`, on its `RDATE`s, or once a year by
  its `RRULE` until that ends. The offset of the part that came into force last
  applies, so a zone whose rules changed over the years is read by those of the
  year in question.

    * **No `DAYLIGHT` part**: one offset all year.
    * **Before the first onset**, which the RFC leaves undefined and clients that
      date their parts in the current year run into: the yearly rules as if they
      had always been in force, else the standard offset.
    * **A time that happens twice**, when the clocks go back, is the first of the
      two; **one that never happens**, when they go forward, is the moment they
      do. A zone of the database is read the same way
      (`Tymeslot.Utils.DateTimeUtils.resolve_local/3`).
    * **A part that cannot be read** (no `TZOFFSETTO`, neither a `DTSTART` nor a
      rule, a rule that does not name a day of the year) leaves the changes of the clock unknown. The zone
      then has its standard offset all year and `readable?` is false, for the
      caller to tell. A definition without any offset is left out.
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Timezones
  alias Tymeslot.Utils.DateTimeUtils.ICal

  # Where a long content line was folded (RFC 5545 §3.1).
  @folds ["\r\n ", "\r\n\t", "\n ", "\n\t"]

  # No zone has changed its clocks this often, and every part and date is looked
  # at for each time converted.
  @max_changes 500

  @day 86_400

  # The start of a yearly rule whose part names none.
  @always ~N[1601-01-01 00:00:00]

  @enforce_keys [:standard, :parts]
  defstruct [:standard, :parts, readable?: true]

  # Offsets are seconds east of UTC. `from` is the offset the part takes over
  # from, by which its onsets are written. `dates` are its onsets that no rule
  # makes.
  @typep part :: %{
           from: integer(),
           to: integer(),
           first: NaiveDateTime.t(),
           rule: yearly() | nil,
           until: DateTime.t() | nil,
           dates: [NaiveDateTime.t()]
         }

  # The day of the year: the nth weekday of a month, the first such weekday among
  # some days of it, or one day.
  @typep yearly ::
           {:nth, month :: 1..12, ordinal :: integer(), weekday :: 1..7}
           | {:among, month :: 1..12, days :: [integer()], weekday :: 1..7}
           | {:day, month :: 1..12, day :: integer()}

  @type t :: %__MODULE__{standard: integer(), parts: [part()], readable?: boolean()}

  @doc """
  Extracts every `VTIMEZONE` component from raw iCalendar `content` into a map
  of sanitised `TZID` → `t()`. Keys are sanitised with `Timezones.sanitize/1` so
  lookups line up with the parser's already-sanitised `TZID` parameter values.
  """
  @spec parse(binary()) :: %{optional(String.t()) => t()}
  def parse(content) when is_binary(content) do
    ~r/BEGIN:VTIMEZONE\r?\n(.*?)\r?\nEND:VTIMEZONE/s
    |> Regex.scan(content)
    |> Enum.flat_map(fn [_match, body] -> body |> String.replace(@folds, "") |> parse_zone() end)
    |> Map.new()
  end

  @doc "The wall-clock time `naive` in the zone, as a UTC DateTime."
  @spec to_utc(t(), NaiveDateTime.t()) :: DateTime.t()
  def to_utc(%__MODULE__{} = zone, %NaiveDateTime{} = naive) do
    wall = seconds(naive)
    offsets = offsets_around(zone, naive)

    zone
    |> Map.fetch!(:standard)
    |> instant(offsets, wall)
    |> DateTime.from_gregorian_seconds()
  end

  @doc "The instant `datetime` on the zone's clock."
  @spec to_local(t(), DateTime.t()) :: NaiveDateTime.t()
  def to_local(%__MODULE__{} = zone, %DateTime{} = datetime) do
    {at, _microsecond} = DateTime.to_gregorian_seconds(datetime)

    offset =
      zone
      |> offsets_around(DateTime.to_naive(datetime))
      |> Enum.take_while(fn {onset, _offset} -> onset <= at end)
      |> List.last({nil, zone.standard})
      |> elem(1)

    NaiveDateTime.from_gregorian_seconds(at + offset)
  end

  # --- Which offset applies ---

  # The first instant the clock shows `wall`: the one under an offset that is
  # still in force then, or the change of the clock that skips it.
  defp instant(offset, [], wall), do: wall - offset

  defp instant(offset, [{onset, next} | later], wall) do
    cond do
      wall - offset < onset -> wall - offset
      wall - next < onset -> onset
      true -> instant(next, later, wall)
    end
  end

  # The changes of the clock that decide the offset at `naive`, on either side of
  # it, in order: each the instant, in seconds, and the offset from there on.
  defp offsets_around(zone, naive) do
    changes = changes(zone.parts, naive.year, &in_force?/3)
    before = seconds(naive) - @day

    if Enum.any?(changes, fn {onset, _offset} -> onset <= before end),
      do: changes,
      else: changes(zone.parts, naive.year, fn _part, _onset, _at -> true end)
  end

  defp changes(parts, year, in_force?) do
    parts
    |> Enum.flat_map(fn part ->
      for onset <- onsets(part, year),
          at = seconds(onset) - part.from,
          in_force?.(part, onset, at),
          do: {at, part.to}
    end)
    |> Enum.sort()
  end

  # The years around `year`, and the last of a rule that ended before them.
  defp onsets(%{rule: nil, dates: dates}, _year), do: dates

  defp onsets(%{until: until} = part, year) do
    years =
      if until && until.year < year,
        do: [until.year - 1, until.year],
        else: [year - 1, year, year + 1]

    for(year <- years, onset = onset(part, year), do: onset) ++ part.dates
  end

  defp in_force?(part, onset, at) do
    NaiveDateTime.compare(onset, part.first) != :lt and
      (is_nil(part.until) or at <= part.until |> DateTime.to_gregorian_seconds() |> elem(0))
  end

  defp onset(%{rule: rule, first: first}, year) do
    with {:ok, date} <- date_in(rule, year),
         do: NaiveDateTime.new!(date, NaiveDateTime.to_time(first))
  end

  defp date_in({:day, month, day}, year), do: valid_date(year, month, day)

  defp date_in({:among, month, days, weekday}, year) do
    days
    |> Enum.sort()
    |> Enum.find_value(fn day ->
      with {:ok, date} <- valid_date(year, month, day),
           true <- Date.day_of_week(date) == weekday,
           do: {:ok, date},
           else: (_other_day -> nil)
    end)
  end

  defp date_in({:nth, month, ordinal, weekday}, year) when ordinal > 0 do
    with {:ok, first} <- valid_date(year, month, 1) do
      offset = Integer.mod(weekday - Date.day_of_week(first), 7)
      valid_date(year, month, 1 + offset + (ordinal - 1) * 7)
    end
  end

  defp date_in({:nth, month, ordinal, weekday}, year) do
    with {:ok, first} <- valid_date(year, month, 1) do
      last = Date.end_of_month(first)
      offset = Integer.mod(Date.day_of_week(last) - weekday, 7)
      valid_date(year, month, last.day - offset + (ordinal + 1) * 7)
    end
  end

  defp valid_date(year, month, day) do
    case Date.new(year, month, day) do
      {:ok, date} -> {:ok, date}
      {:error, _reason} -> nil
    end
  end

  defp seconds(naive), do: naive |> NaiveDateTime.to_gregorian_seconds() |> elem(0)

  # --- Reading a definition ---

  defp parse_zone(body) do
    parts =
      ~r/BEGIN:(STANDARD|DAYLIGHT)\r?\n(.*?)\r?\nEND:\1/s
      |> Regex.scan(body)
      |> Enum.map(fn [_match, kind, lines] ->
        {kind, lines |> String.split(["\r\n", "\n"], trim: true) |> parse_part()}
      end)

    with tzid when is_binary(tzid) <- tzid(body),
         offset when is_integer(offset) <- standard_offset(parts) do
      [{tzid, zone(offset, Enum.map(parts, &elem(&1, 1)))}]
    else
      _unusable -> []
    end
  end

  defp standard_offset(parts) do
    offsets = for {kind, %{to: to}} when is_integer(to) <- parts, do: {kind, to}

    case List.keyfind(offsets, "STANDARD", 0) || List.first(offsets) do
      {_kind, offset} -> offset
      nil -> nil
    end
  end

  # When parts of one offset come into force makes no difference.
  defp zone(standard, parts) do
    cond do
      Enum.all?(parts, &(&1.to == standard)) ->
        %__MODULE__{standard: standard, parts: []}

      Enum.all?(parts, & &1.readable?) and few_changes?(parts) ->
        %__MODULE__{standard: standard, parts: parts}

      true ->
        %__MODULE__{standard: standard, parts: [], readable?: false}
    end
  end

  defp few_changes?(parts),
    do: Enum.sum_by(parts, &(1 + length(&1.dates))) <= @max_changes

  # A `TEXT` value, so its commas are escaped.
  defp tzid(body) do
    case Regex.run(~r/^TZID:(.+?)\r?$/m, body) do
      [_match, raw] -> raw |> ContentLines.unescape() |> Timezones.sanitize()
      _none -> nil
    end
  end

  defp parse_part(lines) do
    to = offset(value(lines, "TZOFFSETTO"))
    rule = value(lines, "RRULE")
    first = local_time(value(lines, "DTSTART")) || (rule && @always)
    dates = listed(lines)
    yearly = rule && first && yearly(rule, first)

    %{
      to: to,
      from: offset(value(lines, "TZOFFSETFROM")) || to,
      first: first,
      rule: yearly && elem(yearly, 0),
      until: yearly && elem(yearly, 1),
      dates: if(yearly, do: dates, else: [first | dates]),
      readable?:
        is_integer(to) and first != nil and (rule == nil or yearly != nil) and
          nil not in dates
    }
  end

  # Of a rule only the day of the year it names is followed, and when it ends.
  defp yearly(value, first) do
    with {:ok, %RRule{freq: :yearly, interval: 1, count: nil, other: []} = rule} <-
           RRule.parse(value),
         {:ok, day} <- day_of_year(rule, first) do
      {day, RRule.until_instant(rule, "Etc/UTC")}
    else
      _unreadable -> nil
    end
  end

  defp day_of_year(%RRule{by_month: by_month} = rule, first) when by_month in [nil, []],
    do: if(rule.by_day, do: :error, else: day_of_year(%{rule | by_month: [first.month]}, first))

  defp day_of_year(%RRule{by_month: [month]} = rule, first) do
    case {rule.by_day, rule.by_month_day, rule.by_set_pos} do
      {nil, nil, nil} -> {:ok, {:day, month, first.day}}
      {nil, [day], nil} when day > 0 -> {:ok, {:day, month, day}}
      {[{nil, weekday}], nil, [ordinal]} -> nth(month, ordinal, weekday)
      {[{nil, weekday}], [_day | _days] = days, nil} -> {:ok, {:among, month, days, weekday}}
      {[{ordinal, weekday}], nil, nil} when is_integer(ordinal) -> nth(month, ordinal, weekday)
      _several_days -> :error
    end
  end

  defp day_of_year(_several_months, _first), do: :error

  defp nth(month, ordinal, weekday) when ordinal in [-5, -4, -3, -2, -1, 1, 2, 3, 4, 5],
    do: {:ok, {:nth, month, ordinal, weekday}}

  defp nth(_month, _ordinal, _weekday), do: :error

  defp value(lines, name) do
    with line when is_binary(line) <- ContentLines.find(name, lines),
         do: line |> ContentLines.split_value() |> elem(1) |> String.trim()
  end

  # A date that cannot be read is nil. A period is placed by its start.
  defp listed(lines) do
    for line <- lines,
        ContentLines.property_name(line) == "RDATE",
        value <- line |> ContentLines.split_value() |> elem(1) |> String.split(",", trim: true),
        do: value |> String.split("/") |> hd() |> String.trim() |> local_time()
  end

  defp local_time(nil), do: nil

  defp local_time(value) do
    case ICal.parse_ical_datetime(value) do
      {:ok, %NaiveDateTime{} = naive} -> naive
      {:ok, %Date{} = date} -> NaiveDateTime.new!(date, ~T[00:00:00])
      {:error, _reason} -> nil
    end
  end

  defp offset(nil), do: nil

  defp offset(value) do
    case Regex.run(~r/^([+-])(\d{2})(\d{2})(\d{2})?$/, value) do
      [_match, sign, hours, minutes | rest] ->
        [hours, minutes, seconds] =
          Enum.map([hours, minutes, List.first(rest, "0")], &String.to_integer/1)

        total = hours * 3600 + minutes * 60 + seconds
        if sign == "-", do: -total, else: total

      _unreadable ->
        nil
    end
  end
end
