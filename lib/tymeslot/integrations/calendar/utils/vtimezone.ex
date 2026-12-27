defmodule Tymeslot.Integrations.Calendar.VTimezone do
  # The years a yearly rule is followed in.
  @years 1970..2070

  # Room for the whole history of any zone, which is a few hundred. A rule counts
  # the years it is followed in, so one that has ended costs no more than the
  # changes it made: some calendars list a pair of those for every year.
  @max_changes 5_000

  # A calendar has a few at most. Each costs its changes to work out.
  @max_zones 50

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
  year in question. The changes are worked out once, when the definition is read,
  so converting a time costs the same however long the definition is.

    * **No `DAYLIGHT` part**: one offset all year.
    * **Before the first onset**, which the RFC leaves undefined and clients that
      date their parts in the current year run into: the first yearly rules, one for
      each offset, as if they had always been in force, else the standard offset.
    * **A time that happens twice**, when the clocks go back, is the first of the
      two; **one that never happens**, when they go forward, is the moment they
      do. A zone of the database is read the same way
      (`Tymeslot.Utils.DateTimeUtils.resolve_local/3`).
    * **A part that cannot be read** (no `TZOFFSETTO`, neither a `DTSTART` nor a
      rule, a rule that does not name a day of the year) leaves the changes of
      the clock unknown. The zone then has its standard offset all year and
      `readable?` is false, for the caller to tell. So does a definition that makes
      far more changes than any zone has, and each past the #{@max_zones}th of a
      document. A definition without any offset is left out.
    * **Outside #{@years.first} to #{@years.last}** no rule is followed: the clock
      stays as it was last set, and is standard before.
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Timezones
  alias Tymeslot.Utils.DateTimeUtils.ICal

  # Where a long content line was folded (RFC 5545 §3.1).
  @folds ["\r\n ", "\r\n\t", "\n ", "\n\t"]

  @day 86_400

  # The start of a yearly rule whose part names none.
  @always ~N[1601-01-01 00:00:00]

  # The size of a change in `changes`.
  @change_bytes 12

  @enforce_keys [:standard]
  defstruct [:standard, offsets: [], changes: <<>>, readable?: true]

  # Offsets are seconds east of UTC, and times seconds of the Gregorian calendar.
  # `from` is the offset the part takes over from, by which its onsets are
  # written. `dates` are its onsets that no rule makes.
  @typep part :: %{
           from: integer(),
           to: integer(),
           first: integer(),
           rule: yearly() | nil,
           until: integer() | nil,
           dates: [integer()]
         }

  # The day of the year: the nth weekday of a month, the first such weekday among
  # some days of it, or one day.
  @typep yearly ::
           {:nth, month :: 1..12, ordinal :: integer(), weekday :: 1..7}
           | {:among, month :: 1..12, days :: [integer()], weekday :: 1..7}
           | {:day, month :: 1..12, day :: integer()}

  @typedoc """
  `offsets` are those of the first `STANDARD` and the first `DAYLIGHT` part.
  `changes` holds the changes of the clock in order, each the instant and the
  offset from there on. It is a binary because every event read in the zone
  carries it: one is searched by halves, and shared between processes rather
  than copied for each event.
  """
  @type t :: %__MODULE__{
          standard: integer(),
          offsets: [integer()],
          changes: binary(),
          readable?: boolean()
        }

  @doc """
  Extracts the `VTIMEZONE` components of raw iCalendar `content` whose `TZID` the
  time zone database does not know into a map of sanitised `TZID` → `t()`. Keys
  are sanitised with `Timezones.sanitize/1` so lookups line up with the parser's
  already-sanitised `TZID` parameter values.
  """
  @spec parse(binary()) :: %{optional(String.t()) => t()}
  def parse(content) when is_binary(content) do
    content
    |> components("VTIMEZONE")
    |> Enum.flat_map(fn {_name, body} -> body |> String.replace(@folds, "") |> parse_zone() end)
    |> Map.new()
    |> Enum.with_index(fn {tzid, {[standard | _daylight] = offsets, parts}}, index ->
      {tzid, %{zone(standard, parts, index < @max_zones) | offsets: offsets}}
    end)
    |> Map.new()
  end

  @doc "Whether the time zone database knows `tzid`."
  @spec database_knows?(String.t()) :: boolean()
  # Probed at a fixed instant without a change of the clock, so that a known zone
  # never reports as unknown by a gap or an ambiguity.
  def database_knows?(tzid),
    do: not match?({:error, _reason}, DateTime.from_naive(~N[2020-06-15 12:00:00], tzid))

  @doc "The wall-clock time `naive` in the zone, as a UTC DateTime."
  @spec to_utc(t(), NaiveDateTime.t()) :: DateTime.t()
  def to_utc(%__MODULE__{changes: changes} = zone, %NaiveDateTime{} = naive) do
    wall = seconds(naive)
    # No offset is a whole day, so the changes further off do not matter.
    next = count_until(changes, wall - @day)

    zone
    |> offset_after(next)
    |> instant(changes_until(changes, next, wall + @day), wall)
    |> DateTime.from_gregorian_seconds()
  end

  @doc "The instant `datetime` on the zone's clock."
  @spec to_local(t(), DateTime.t()) :: NaiveDateTime.t()
  def to_local(%__MODULE__{} = zone, %DateTime{} = datetime) do
    {at, _microsecond} = DateTime.to_gregorian_seconds(datetime)
    offset = offset_after(zone, count_until(zone.changes, at))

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

  defp offset_after(zone, 0), do: zone.standard
  defp offset_after(zone, count), do: zone.changes |> change(count - 1) |> elem(1)

  # How many of the changes had been made at the instant `at`.
  defp count_until(changes, at), do: count_until(changes, at, 0, count(changes))

  defp count_until(_changes, _at, count, count), do: count

  defp count_until(changes, at, low, high) do
    middle = div(low + high, 2)

    case change(changes, middle) do
      {onset, _offset} when onset <= at -> count_until(changes, at, middle + 1, high)
      _later -> count_until(changes, at, low, middle)
    end
  end

  # The changes from the `index`th on, up to the instant `at`.
  defp changes_until(changes, index, at) do
    if index < count(changes) do
      {onset, _offset} = change = change(changes, index)
      if onset <= at, do: [change | changes_until(changes, index + 1, at)], else: []
    else
      []
    end
  end

  defp count(changes), do: div(byte_size(changes), @change_bytes)

  defp change(changes, index) do
    <<onset::signed-64, offset::signed-32>> =
      binary_part(changes, index * @change_bytes, @change_bytes)

    {onset, offset}
  end

  # --- When the clock changes ---

  # Every change the parts make. Before the first of them, the first yearly rules
  # are taken to have been in force already.
  @spec changes([part()]) :: binary()
  defp changes(parts) do
    made = parts |> Enum.flat_map(&made/1) |> Enum.sort()
    first = List.first(made)

    before =
      for part <- first_rules(parts),
          at <- yearly_onsets(part, years_before(first)),
          change = {at, part.to},
          is_nil(first) or change < first,
          do: change

    for {at, offset} <- Enum.sort(before) ++ made,
        into: <<>>,
        do: <<at::signed-64, offset::signed-32>>
  end

  defp made(part) do
    for at <- Enum.map(part.dates, &(&1 - part.from)) ++ yearly_onsets(part, years_of(part)),
        at >= part.first - part.from,
        is_nil(part.until) or at <= part.until,
        do: {at, part.to}
  end

  # The first rule to bring in each offset, of those not over before the years
  # rules are followed in.
  defp first_rules(parts) do
    parts
    |> Enum.filter(&(&1.rule && (is_nil(&1.until) or year(&1.until) >= @years.first)))
    |> Enum.sort_by(& &1.first)
    |> Enum.uniq_by(& &1.to)
  end

  # The years a rule can make a change in, by when it starts and ends.
  defp years_of(part) do
    ends = if part.until, do: year(part.until) + 1, else: @years.last
    max(year(part.first), @years.first)..min(ends, @years.last)//1
  end

  defp years_before(nil), do: @years
  defp years_before({at, _offset}), do: @years.first..min(year(at) + 1, @years.last)//1

  defp year(seconds) do
    {year, _month, _day} =
      seconds |> Integer.floor_div(@day) |> :calendar.gregorian_days_to_date()

    year
  end

  defp yearly_onsets(%{rule: nil}, _years), do: []

  defp yearly_onsets(part, years) do
    for year <- years,
        day = day_in(part.rule, year),
        do: day * @day + Integer.mod(part.first, @day) - part.from
  end

  # The day a rule names in `year`, counted as the Gregorian calendar does, or
  # nil when that year has none.
  defp day_in({:day, month, day}, year) do
    if :calendar.valid_date(year, month, day),
      do: :calendar.date_to_gregorian_days(year, month, day)
  end

  defp day_in({:among, month, days, weekday}, year) do
    {first, last} = month_days(year, month)

    days
    |> Enum.sort()
    |> Enum.map(&(first + &1 - 1))
    |> Enum.find(&(&1 in first..last and weekday(&1) == weekday))
  end

  defp day_in({:nth, month, ordinal, weekday}, year) do
    {first, last} = month_days(year, month)

    day =
      if ordinal > 0,
        do: first + Integer.mod(weekday - weekday(first), 7) + (ordinal - 1) * 7,
        else: last - Integer.mod(weekday(last) - weekday, 7) + (ordinal + 1) * 7

    if day in first..last, do: day
  end

  defp month_days(year, month) do
    first = :calendar.date_to_gregorian_days(year, month, 1)
    {first, first + :calendar.last_day_of_the_month(year, month) - 1}
  end

  # The first day counted is a Saturday.
  defp weekday(day), do: Integer.mod(day + 5, 7) + 1

  defp seconds(naive), do: naive |> NaiveDateTime.to_gregorian_seconds() |> elem(0)

  # --- Reading a definition ---

  # The components of `text` that `names` matches, in order, each as its name and
  # what is between its first line and its last. One that is not closed before
  # the next begins is left out. The text is cut where they begin and each piece
  # searched for its own end: looking for the end from each beginning on would
  # read the rest of the text again for every component never closed.
  defp components(text, names) do
    [_before | begun] = Regex.split(~r/^BEGIN:(?=(?:#{names})\r?\n)/m, text)

    for component <- begun,
        [name, rest] = String.split(component, ["\r\n", "\n"], parts: 2),
        [body, _after] <- [String.split(rest, ["\r\nEND:" <> name, "\nEND:" <> name], parts: 2)],
        do: {name, body}
  end

  defp parse_zone(body) do
    parts =
      for {kind, lines} <- components(body, "STANDARD|DAYLIGHT"),
          do: {kind, lines |> String.split(["\r\n", "\n"], trim: true) |> parse_part()}

    with tzid when is_binary(tzid) <- tzid(body),
         false <- database_knows?(tzid),
         [_standard | _daylight] = offsets <- offsets(parts) do
      [{tzid, {offsets, Enum.map(parts, &elem(&1, 1))}}]
    else
      _unusable -> []
    end
  end

  # The standard offset, and that of the first `DAYLIGHT` part.
  defp offsets(parts) do
    for kind <- ["STANDARD", "DAYLIGHT"],
        {_kind, %{to: to}} <- [
          Enum.find(parts, fn {of_kind, part} -> of_kind == kind and is_integer(part.to) end)
        ],
        uniq: true,
        do: to
  end

  # When parts of one offset come into force makes no difference.
  defp zone(standard, parts, followed?) do
    cond do
      Enum.all?(parts, &(&1.to == standard)) ->
        %__MODULE__{standard: standard}

      followed? and Enum.all?(parts, & &1.readable?) and cost(parts) <= @max_changes ->
        %__MODULE__{standard: standard, changes: changes(parts)}

      true ->
        %__MODULE__{standard: standard, readable?: false}
    end
  end

  # How many changes `changes/1` goes through at most.
  defp cost(parts) do
    length(first_rules(parts)) * Range.size(@years) +
      Enum.sum_by(parts, fn part ->
        length(part.dates) + if(part.rule, do: Range.size(years_of(part)), else: 0)
      end)
  end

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
      first: first && seconds(first),
      rule: yearly && elem(yearly, 0),
      until: yearly && elem(yearly, 1),
      dates: Enum.map(if(yearly, do: dates, else: [first | dates]), &(&1 && seconds(&1))),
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
      until = RRule.until_instant(rule, "Etc/UTC")
      {day, until && until |> DateTime.to_gregorian_seconds() |> elem(0)}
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
        if total < @day, do: if(sign == "-", do: -total, else: total)

      _unreadable ->
        nil
    end
  end
end
