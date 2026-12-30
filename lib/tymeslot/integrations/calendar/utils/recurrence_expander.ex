defmodule Tymeslot.Integrations.Calendar.RecurrenceExpander do
  @moduledoc """
  Expands recurring calendar events (RRULE and RDATE) into individual
  occurrences within a given date range.

  CalDAV servers return master events with RRULE strings, lists of dates and
  the original start/end times. This module generates concrete occurrences so the
  availability layer can detect conflicts on future dates.

  Google Calendar handles this server-side with `singleEvents=true`;
  this module provides the equivalent for CalDAV providers.
  """

  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Utils.DateTimeUtils

  require Logger

  # Safety cap: `expand/4` never returns more occurrences made by one rule than
  # the range has dates, counted in whole days plus this many for the dates
  # it starts and ends on (in the series' own zone, they can be two more). The
  # rules stepped here are daily or coarser, and every date takes the first
  # start's one wall-clock time, so a rule makes at most one start per date:
  # the cap binds only on a rule this module misreads, and warns when it
  # does. It counts occurrences inside the range, not steps from the series'
  # first start, so a series that has run for years still shows in full.
  @spare_dates 2

  # Runaway guard: `expand/4` stops, with a warning, after this many periods
  # (days, weeks, months or years of the rule's FREQ) whatever they yield, so
  # a rule that never reaches the range cannot spin for ever. A series
  # without `COUNT` is first fast-forwarded to the range (`periods_to_skip/3`),
  # so this only binds on a series with a `COUNT` that has run for a very long
  # time.
  @max_steps 100_000

  # How far `last_start/2` steps a rule it cannot work out directly: two
  # years, a millisecond or so, as an `.ics` import judges thousands of series.
  @max_last_start_days 731

  @doc """
  Expands a single event into its occurrences within `[range_start, range_end]`.

  An event without a recurrence rule repeats on its `:rdates`: its occurrences
  are its own start and those. So does one with an unparseable RRULE. Without
  `:rdates` either is returned as it is, in a single-element list (fail-open:
  better to show the master event than silently drop it).

  Every occurrence lasts as long as the event does from its `:start_time` to
  its `:end_time`, to the second (RFC 5545 §3.8.5.3). An event whose length is
  given in days (`DURATION:P1D`) carries it as `:nominal_length`, those days and
  the seconds beside them, and each occurrence then ends at the same time of day
  that many days later, whatever the clocks do between (§3.3.6).

  A series repeats at the time of day of its `:start_time`, unless that was
  written as a time the clocks skip on its date, and so names a later one. The
  event then carries the time as written, on the clock of the series, as its
  `:start_slot`.

  ## Options

    * `:exdates` - occurrences to exclude: `DateTime`s, or `Date`s, which
      exclude a timed series' occurrence on that day in the series' zone
    * `:rdates` - extra occurrence starts (RDATE) to add to those the rule
      makes. A `Date` for a timed series is that day at the series' time of
      day, and a `DateTime` for an all-day one the day it falls on
    * `:max_occurrences` - the most occurrences the rule may make, below the
      cap the range sets (one per date); a caller comparing rules passes it to
      bound the work. A series cut short by either is warned about.

  """
  @spec expand(map(), DateTime.t() | Date.t(), DateTime.t() | Date.t(), keyword()) :: [map()]
  def expand(event, range_start, range_end, opts \\ []) do
    dates = %{exdates: Keyword.get(opts, :exdates, []), rdates: Keyword.get(opts, :rdates, [])}
    rule = parsed_rule(event[:recurrence_rule])

    if is_nil(rule) and dates.rdates == [] do
      [event]
    else
      limits = {:capped, Keyword.get(opts, :max_occurrences)}
      generate_occurrences(event, rule, range_start, range_end, dates, limits)
    end
  end

  # `RRule.parse/1` reads every part this module follows (RFC 5545 §3.3.10).
  # Any other part (BYWEEKNO, BYYEARDAY, BYHOUR, ...) is ignored, so the series
  # may then miss occurrences: `Recurrence.RuleGaps` tells, as it does of a
  # rule that cannot be parsed.
  defp parsed_rule(rrule) when is_binary(rrule) do
    case RRule.parse(rrule) do
      {:ok, rule} -> rule
      :error -> nil
    end
  end

  defp parsed_rule(_no_rule), do: nil

  @doc """
  How many occurrences `rule` makes from `first`, the series' first start, up
  to but not including `boundary`, counted exactly as `expand/4` generates
  them. Excluded occurrences are not left out: RFC 5545 counts them towards
  a `COUNT` all the same.

  Splitting a series in two at `boundary` takes this many occurrences off the
  second half's `COUNT`. `first` is a `Date` for an all-day series and a
  `DateTime` in the series' own zone for a timed one, so the count steps on
  its wall clock across a DST change.

  Unlike `expand/4`, the count is not capped by the range's
  occurrence cap and steps through every one from `first`: `boundary` bounds it,
  and so does the rule's own `COUNT`, so a split far into a long series still
  takes the right number off. The count is only right for a rule
  `countable?/1` accepts.

  `start_slot` is the first start as written, where the clocks skip it (see
  `expand/4`).
  """
  @spec count_before(
          String.t(),
          Date.t() | DateTime.t(),
          Date.t() | DateTime.t(),
          NaiveDateTime.t() | nil
        ) :: non_neg_integer()
  def count_before(rule, first, boundary, start_slot \\ nil) do
    last = boundary |> step_datetime() |> DateTime.add(-1, :second)
    event = %{start_time: first, end_time: first, recurrence_rule: rule, start_slot: start_slot}

    case RRule.parse(rule) do
      {:ok, parsed} ->
        event
        |> generate_occurrences(parsed, first, last, %{exdates: [], rdates: []}, :uncapped)
        |> length()

      # `expand/4` shows an unreadable rule's event once, as it is.
      :error ->
        1
    end
  end

  @doc """
  Whether an occurrence `rule` makes starts at `start`, with `first`, the
  series' first start, and `start_slot` read as in `count_before/4`. `first`
  itself always is one.
  """
  @spec makes?(
          String.t(),
          Date.t() | DateTime.t(),
          Date.t() | DateTime.t(),
          NaiveDateTime.t() | nil
        ) :: boolean()
  def makes?(rule, first, start, start_slot \\ nil) do
    event = %{start_time: first, end_time: first, recurrence_rule: rule, start_slot: start_slot}
    at = step_datetime(start)

    case RRule.parse(rule) do
      {:ok, parsed} ->
        generate_occurrences(event, parsed, at, at, %{exdates: [], rdates: []}, :uncapped) != []

      # `expand/4` shows an unreadable rule's event once, as it is.
      :error ->
        DateTime.compare(step_datetime(first), at) == :eq
    end
  end

  @doc """
  The start of the last occurrence `rule` makes from `first` before its
  `COUNT` runs out, as `expand/4` generates them; `first`, the start returned
  and exclusions are read as in `count_before/3`.

  The work is bounded whatever the `COUNT` and however old `first` is. A rule
  repeating only by `FREQ` and `INTERVAL`, from a day every period holds, is
  worked out directly; any other is stepped for at most #{@max_last_start_days}
  days, and is `:unknown` past them, as without a `COUNT` or a readable rule.
  """
  @spec last_start(String.t(), Date.t() | DateTime.t()) ::
          {:ok, Date.t() | DateTime.t()} | :unknown
  def last_start(rule, first) do
    with {:ok, %RRule{count: count} = parsed} when is_integer(count) and count > 0 <-
           RRule.parse(rule),
         start_dt = step_datetime(first),
         {:ok, last} <- last_start_dt(start_dt, stepping(parsed, start_dt, nil)) do
      {:ok, if(is_struct(first, DateTime), do: last, else: DateTime.to_date(last))}
    else
      _no_count_or_unknown -> :unknown
    end
  end

  # Every period of a rule without BYxxx parts yields the first start's day,
  # bar a month or year lacking it (the 31st, 29 February), so the last start
  # is `COUNT - 1` periods on; one past the year 9999 is `:unknown`.
  defp last_start_dt(start_dt, %{count: count} = rule) do
    first_date = DateTime.to_date(start_dt)

    cond do
      not direct?(rule, first_date) ->
        stepped_last_start(start_dt, rule)

      (count - 1) * rule.interval > periods_between(first_date, ~D[9999-12-31], rule) ->
        :unknown

      true ->
        {:ok, rebuild_in_zone(start_dt, nth_period(first_date, rule, count - 1))}
    end
  end

  defp direct?(rule, first_date) do
    Enum.all?([:by_day, :by_month_day, :by_month, :by_set_pos, :until], &is_nil(rule[&1])) and
      every_period_holds?(rule.freq, first_date)
  end

  defp every_period_holds?(:monthly, date), do: date.day <= 28
  defp every_period_holds?(:yearly, date), do: {date.month, date.day} != {2, 29}
  defp every_period_holds?(_daily_or_weekly, _date), do: true

  # Stopping short of `COUNT` within the horizon means UNTIL ended the series
  # when it falls first, and the horizon cut it off otherwise.
  defp stepped_last_start(start_dt, rule) do
    horizon = DateTime.add(start_dt, @max_last_start_days, :day)

    starts =
      start_dt
      |> occurrence_starts(rule, {start_dt, horizon}, {0, 0}, :uncapped)
      |> Enum.to_list()

    until_first? = is_struct(rule.until, DateTime) and DateTime.before?(rule.until, horizon)

    if starts != [] and (length(starts) == rule.count or until_first?),
      do: {:ok, List.last(starts)},
      else: :unknown
  end

  @doc """
  Whether a series split may take `count_before/3` off `rule`'s `COUNT`:
  whether `rule` repeats only by `FREQ`, `INTERVAL`, `COUNT`, `UNTIL`, `WKST`
  and a `BYDAY` without ordinals. `expand/4` and `count_before/3` also follow
  `BYMONTHDAY`, `BYMONTH`, `BYSETPOS` and an ordinal `BYDAY` such as `2MO`,
  but a split of a `COUNT` over those is not accepted, so it stays refused
  rather than ending on another date than the series did.

  A rule repeating on several days every few weeks is countable only when
  its week start (`WKST`) makes no difference.
  """
  @spec countable?(String.t() | RRule.t()) :: boolean()
  def countable?(rule) when is_binary(rule) do
    case RRule.parse(rule) do
      {:ok, parsed} -> countable?(parsed)
      :error -> false
    end
  end

  def countable?(%RRule{other: [], by_month_day: nil, by_month: nil, by_set_pos: nil} = rule) do
    by_day = rule.by_day || []

    Enum.all?(by_day, fn {ordinal, _weekday} -> is_nil(ordinal) end) and
      (rule.week_start in [nil, 1] or rule.interval == 1 or length(by_day) < 2)
  end

  def countable?(%RRule{}), do: false

  # --- Private: Occurrence generation ---

  # `rule` is `nil` for a series that repeats on its listed dates alone.
  # `{:capped, most}` (for `expand/4`) fast-forwards to the range where it
  # can, and bounds the periods stepped by `@max_steps` and the occurrences
  # the rule makes by the range's dates (`@spare_dates`) or `most`, if lower.
  # `:uncapped` (for `count_before/3`) steps every occurrence from the first
  # start, bounded only by the rule's own end and `range_end`, so the count it
  # makes is exact.
  defp generate_occurrences(event, rule, range_start, range_end, dates, limits) do
    # All-day events store Date structs; normalise to DateTime for uniform arithmetic
    all_day? = is_struct(event.start_time, Date) and not is_struct(event.start_time, DateTime)
    start_dt = step_datetime(event.start_time)
    end_dt = step_datetime(event.end_time) || DateTime.add(start_dt, 30, :minute)
    length = event[:nominal_length] || {0, DateTime.diff(end_dt, start_dt, :second)}
    range = {step_datetime(range_start), step_datetime(range_end)}
    exclusions = exclusions(dates.exdates, all_day?)
    slot = event[:start_slot] || DateTime.to_naive(start_dt)

    start_dt
    |> starts_in_range(rule && stepping(rule, start_dt, slot), range, length, limits)
    |> Stream.reject(&excluded?(&1, exclusions))
    |> within_occurrence_cap(limits, elem(range, 0), elem(range, 1))
    |> with_rdates(
      listed_starts(dates.rdates, start_dt, NaiveDateTime.to_time(slot), all_day?),
      &(overlaps?(&1, length, range) and not excluded?(&1, exclusions))
    )
    |> Enum.map(&build_occurrence(event, &1, length, all_day?))
  end

  defp starts_in_range(start_dt, nil, range, length, _limits),
    do: Enum.filter([start_dt], &overlaps?(&1, length, range))

  defp starts_in_range(start_dt, rule, range, length, limits),
    do: occurrence_starts(start_dt, rule, range, length, limits)

  # When an occurrence of `length` starting at `start` ends.
  defp ends_at(start, {0, seconds}), do: DateTime.add(start, seconds, :second)

  defp ends_at(start, {days, seconds}) do
    start
    |> rebuild_in_zone(start |> DateTime.to_date() |> Date.add(days))
    |> DateTime.add(seconds, :second)
  end

  # EXDATE names an occurrence by its start, or, as some clients write it for
  # a timed series, by its day alone (`EXDATE;VALUE=DATE`): every occurrence
  # starting that day in the series' zone. An all-day series is stepped at UTC
  # midnight, so its dates are matched as instants like any other.
  defp exclusions(exdates, all_day?) do
    {days, instants} =
      Enum.split_with(exdates, &(not all_day? and is_struct(&1, Date)))

    %{
      days: MapSet.new(days),
      instants: MapSet.new(instants, &(&1 |> step_datetime() |> DateTime.to_unix()))
    }
  end

  # RDATE adds occurrences beside the rule's (RFC 5545 §3.8.5.2), neither
  # counted by COUNT nor bounded by UNTIL. Several may fall on one date, so
  # the per-date cap does not hold for them: their number is bounded by how
  # many dates a calendar may list (`ICalParser`).
  defp with_rdates(starts, listed, keep?) do
    starts
    |> Enum.concat(Stream.filter(listed, keep?))
    |> Enum.sort(DateTime)
    |> Enum.dedup_by(&DateTime.to_unix/1)
  end

  # The listed dates as starts of the series, in its own zone, whose wall clock
  # is what an occurrence is told apart by.
  defp listed_starts(rdates, start_dt, time, all_day?) do
    Stream.map(rdates, fn
      %DateTime{} = at when all_day? -> at |> DateTime.to_date() |> step_datetime()
      %DateTime{} = at -> DateTime.shift_zone!(at, start_dt.time_zone)
      %Date{} = date when all_day? -> step_datetime(date)
      %Date{} = date -> resolve_in_zone(NaiveDateTime.new!(date, time), start_dt.time_zone)
    end)
  end

  # The rule as it is stepped: UNTIL read in the zone the occurrences are
  # stepped in, the series' own (UTC for an all-day series), so the last
  # occurrence falls on the date the recurrence editor shows, and the week
  # starting on Monday unless the rule says otherwise. `slot` is the date and
  # time of day it repeats from.
  defp stepping(rule, start_dt, slot) do
    rule
    |> Map.from_struct()
    |> Map.merge(%{
      until: RRule.until_instant(rule, start_dt.time_zone),
      week_start: rule.week_start || 1,
      slot: slot || DateTime.to_naive(start_dt)
    })
  end

  # The starts the rule makes within the range, in order. The rule is expanded
  # period by period (RFC 5545 §3.3.10): each period of FREQ yields the dates
  # its BYxxx parts select, BYSETPOS picks among them, and every date takes
  # the first start's wall-clock time in its zone. The first start (DTSTART)
  # always counts as the first occurrence, whether or not the rule makes it,
  # and a date the rule makes on that day is not made twice. COUNT counts the
  # starts so made from the first start, before the range and EXDATE are
  # applied.
  defp occurrence_starts(start_dt, rule, {range_start_dt, range_end_dt} = range, length, limits) do
    first_date = NaiveDateTime.to_date(rule.slot)
    time = NaiveDateTime.to_time(rule.slot)
    first_period = period_start(first_date, rule)

    {skip, max_periods} = stepping_bounds(first_period, rule, range_start_dt, length, limits)

    last_date = last_period_date(rule, range_end_dt)

    rule_starts =
      skip
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(&nth_period(first_period, rule, &1))
      |> Stream.take_while(&(Date.compare(&1, last_date) != :gt))
      |> within_step_budget(max_periods, rule)
      |> Stream.flat_map(&period_dates(&1, rule, first_date))
      |> Stream.filter(&(Date.compare(&1, first_date) == :gt))
      |> Stream.map(&resolve_in_zone(NaiveDateTime.new!(&1, time), start_dt.time_zone))

    [start_dt]
    |> Stream.concat(rule_starts)
    |> take_at_most(rule.count)
    |> Stream.take_while(&before_end?(&1, rule, range_end_dt))
    |> Stream.filter(&overlaps?(&1, length, range))
  end

  # Where stepping starts and how far it may go. An occurrence still running
  # when the range starts belongs to it, so the skip stops short of the
  # earliest start that can still be running. A clock change can lengthen a
  # length in days, which one day more covers.
  defp stepping_bounds(first_period, rule, range_start_dt, {days, seconds}, {:capped, _most}) do
    longest_days = if days > 0, do: days + 1, else: 0

    earliest_running =
      range_start_dt |> DateTime.add(-seconds, :second) |> DateTime.add(-longest_days, :day)

    {periods_to_skip(first_period, rule, earliest_running), @max_steps}
  end

  defp stepping_bounds(_first_period, _rule, _range_start_dt, _length, :uncapped), do: {0, nil}

  # Passes on at most `budget` periods, and warns when the range still
  # reaches a period beyond them: the series is then cut short, and its
  # later occurrences are missing. Streams are lazy, so a series that COUNT
  # or the range ends first never gets that far and never warns.
  defp within_step_budget(periods, nil, _rule), do: periods

  defp within_step_budget(periods, budget, rule) do
    periods
    |> Stream.with_index()
    |> Stream.transform(nil, fn
      {_period, ^budget}, acc ->
        Logger.warning(
          "Recurrence expansion stopped after #{budget} periods; " <>
            "the series misses its later occurrences",
          freq: rule.freq,
          count: rule.count
        )

        {:halt, acc}

      {period, _index}, acc ->
        {[period], acc}
    end)
  end

  # The first day of the period of FREQ holding `date`.
  defp period_start(date, %{freq: :daily}), do: date

  defp period_start(date, %{freq: :weekly, week_start: week_start}),
    do: Date.add(date, -rem(Date.day_of_week(date) - week_start + 7, 7))

  defp period_start(date, %{freq: :monthly}), do: Date.beginning_of_month(date)
  defp period_start(date, %{freq: :yearly}), do: Date.new!(date.year, 1, 1)

  defp nth_period(first, %{freq: :daily, interval: interval}, n),
    do: Date.add(first, n * interval)

  defp nth_period(first, %{freq: :weekly, interval: interval}, n),
    do: Date.add(first, 7 * n * interval)

  defp nth_period(first, %{freq: :monthly, interval: interval}, n),
    do: shift_months(first, n * interval)

  defp nth_period(first, %{freq: :yearly, interval: interval}, n),
    do: shift_months(first, 12 * n * interval)

  # How many periods a series can skip to come to just before `range_start`,
  # so a series that began years ago does not step through every occurrence
  # since. Only a series without `COUNT` can skip ahead: `COUNT` is spent on
  # the periods skipped. The skip stops a full period short of the range, so
  # an occurrence that the range's zone puts on another day is not passed.
  defp periods_to_skip(first_period, %{count: nil, interval: interval} = rule, range_start_dt) do
    max(
      div(periods_between(first_period, DateTime.to_date(range_start_dt), rule), interval) - 1,
      0
    )
  end

  defp periods_to_skip(_first_period, _rule, _range_start_dt), do: 0

  defp periods_between(from, to, %{freq: :daily}), do: Date.diff(to, from)
  defp periods_between(from, to, %{freq: :weekly}), do: div(Date.diff(to, from), 7)

  defp periods_between(from, to, %{freq: :monthly}),
    do: to.year * 12 + to.month - (from.year * 12 + from.month)

  defp periods_between(from, to, %{freq: :yearly}), do: to.year - from.year

  # No period starting after this date can hold a start before the range's end
  # or UNTIL. The day's slack covers a zone that puts that instant on the
  # next day.
  defp last_period_date(rule, range_end_dt) do
    [range_end_dt, rule.until]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Date.add(DateTime.to_date(&1), 1))
    |> Enum.min(Date)
  end

  # The dates one period yields, in order.
  defp period_dates(period, rule, first_date) do
    period
    |> candidate_dates(rule, first_date)
    |> Enum.uniq()
    |> Enum.sort(Date)
    |> select_set_pos(rule.by_set_pos)
  end

  # BYDAY, BYMONTHDAY and BYMONTH limit a DAILY rule's days, and BYMONTH a
  # WEEKLY rule's; an ordinal in BYDAY means nothing for either.
  defp candidate_dates(day, %{freq: :daily} = rule, _first_date) do
    if in_months?(day, rule) and on_month_days?(day, rule) and on_weekdays?(day, rule, nil),
      do: [day],
      else: []
  end

  defp candidate_dates(week, %{freq: :weekly} = rule, first_date) do
    weekdays =
      if rule.by_day,
        do: Enum.map(rule.by_day, &elem(&1, 1)),
        else: [Date.day_of_week(first_date)]

    weekdays
    |> Enum.map(&Date.add(week, rem(&1 - rule.week_start + 7, 7)))
    |> Enum.filter(&in_months?(&1, rule))
  end

  defp candidate_dates(month, %{freq: :monthly} = rule, first_date) do
    if in_months?(month, rule), do: month_dates(month, rule, first_date), else: []
  end

  # A YEARLY rule's BYDAY ordinals count within each BYMONTH month when there
  # is one, and within the year otherwise.
  defp candidate_dates(year, %{freq: :yearly, by_month: months} = rule, first_date)
       when is_list(months) do
    months
    |> Enum.sort()
    |> Enum.flat_map(&month_dates(Date.new!(year.year, &1, 1), rule, first_date))
  end

  defp candidate_dates(year, %{freq: :yearly} = rule, first_date) do
    if rule.by_month_day || rule.by_day do
      year_end = Date.new!(year.year, 12, 31)

      Enum.filter(
        Date.range(year, year_end),
        &(on_month_days?(&1, rule) and on_weekdays?(&1, rule, {year, year_end}))
      )
    else
      valid_date(year.year, first_date.month, first_date.day)
    end
  end

  # The days of a month a MONTHLY rule (or a YEARLY one by BYMONTH) selects.
  # Without BYMONTHDAY or BYDAY that is the first start's day.
  defp month_dates(month, rule, first_date) do
    if rule.by_month_day || rule.by_day do
      month_end = Date.end_of_month(month)

      Enum.filter(
        Date.range(month, month_end),
        &(on_month_days?(&1, rule) and on_weekdays?(&1, rule, {month, month_end}))
      )
    else
      valid_date(month.year, month.month, first_date.day)
    end
  end

  # A month (or a year's February) without the first start's day has no
  # occurrence: RFC 5545 §3.3.10 skips a repetition on an invalid date, and
  # it is not counted towards COUNT. Moving it to the month's last day would
  # block a day the series never takes, and spend COUNT on it.
  defp valid_date(year, month, day) do
    case Date.new(year, month, day) do
      {:ok, date} -> [date]
      {:error, _invalid} -> []
    end
  end

  defp in_months?(_date, %{by_month: nil}), do: true
  defp in_months?(date, %{by_month: months}), do: date.month in months

  defp on_month_days?(_date, %{by_month_day: nil}), do: true

  defp on_month_days?(date, %{by_month_day: days}) do
    from_end = date.day - Date.days_in_month(date) - 1
    Enum.any?(days, &(&1 == date.day or &1 == from_end))
  end

  defp on_weekdays?(_date, %{by_day: nil}, _scope), do: true

  defp on_weekdays?(date, %{by_day: by_day}, scope) do
    weekday = Date.day_of_week(date)

    Enum.any?(by_day, fn {ordinal, day} ->
      day == weekday and nth_in_scope?(date, ordinal, scope)
    end)
  end

  # Whether `date` is the `ordinal`th of its weekday within `scope`, the
  # month or year it is counted in; a negative ordinal counts from the end.
  defp nth_in_scope?(_date, nil, _scope), do: true
  defp nth_in_scope?(_date, _ordinal, nil), do: true

  defp nth_in_scope?(date, ordinal, {first, _last}) when ordinal > 0,
    do: div(Date.diff(date, first), 7) + 1 == ordinal

  defp nth_in_scope?(date, ordinal, {_first, last}),
    do: -(div(Date.diff(last, date), 7) + 1) == ordinal

  defp select_set_pos(dates, nil), do: dates

  defp select_set_pos(dates, positions) do
    count = length(dates)

    positions
    |> Enum.flat_map(fn
      position when position > 0 and position <= count -> [Enum.at(dates, position - 1)]
      position when position < 0 and -position <= count -> [Enum.at(dates, position)]
      _out_of_set -> []
    end)
    |> Enum.uniq()
    |> Enum.sort(Date)
  end

  # An all-day series is stepped through as DateTimes at UTC midnight purely
  # for uniform arithmetic, and turned back into dates by `build_occurrence/4`.
  # The instant means nothing: an all-day event's real span depends on the
  # owner's timezone (`Tymeslot.Availability.Events.to_interval/2`).
  defp step_datetime(%DateTime{} = datetime), do: datetime
  defp step_datetime(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
  defp step_datetime(nil), do: nil

  # Passes on at most one occurrence per date of the range, or the caller's
  # `:max_occurrences` when that is lower, and warns when the rule makes
  # more: the series is then cut short.
  defp within_occurrence_cap(occurrences, :uncapped, _range_start, _range_end), do: occurrences

  defp within_occurrence_cap(occurrences, {:capped, most}, range_start, range_end) do
    cap = at_most(max(DateTime.diff(range_end, range_start, :day), 0) + @spare_dates, most)

    occurrences
    |> Stream.with_index()
    |> Stream.transform(nil, fn
      {_occurrence, ^cap}, acc ->
        Logger.warning(
          "Recurrence expansion stopped after #{cap} occurrences; " <>
            "the series misses its later occurrences"
        )

        {:halt, acc}

      {occurrence, _index}, acc ->
        {[occurrence], acc}
    end)
  end

  defp at_most(cap, nil), do: cap
  defp at_most(cap, most), do: min(cap, most)

  defp take_at_most(occurrences, nil), do: occurrences
  defp take_at_most(occurrences, most), do: Stream.take(occurrences, most)

  defp build_occurrence(event, occ_start, length, true = _all_day?) do
    Map.merge(event, %{
      start_time: DateTime.to_date(occ_start),
      end_time: occ_start |> ends_at(length) |> DateTime.to_date()
    })
  end

  defp build_occurrence(event, occ_start, length, false = _all_day?) do
    Map.merge(event, %{
      start_time: occ_start,
      end_time: ends_at(occ_start, length)
    })
  end

  # Rebuilds an occurrence at `new_date` keeping `dt`'s wall-clock time-of-day
  # and timezone. Re-resolving the wall time in the zone on each date is what
  # keeps "every day at 15:00" at 15:00 local across a daylight-saving
  # change, where adding a period to the instant would drift by an hour.
  defp rebuild_in_zone(dt, new_date) do
    new_date
    |> NaiveDateTime.new!(DateTime.to_time(dt))
    |> resolve_in_zone(dt.time_zone)
  end

  # Resolves a naive wall-time into `zone` by the shared DST rule
  # (`DateTimeUtils.resolve_local/3`), falling back to UTC on an unknown zone
  # so an occurrence is never silently lost.
  defp resolve_in_zone(naive, zone) do
    DateTimeUtils.create_datetime_safe(
      NaiveDateTime.to_date(naive),
      NaiveDateTime.to_time(naive),
      zone
    )
  end

  defp shift_months(date, months) do
    total_months = date.year * 12 + (date.month - 1) + months
    year = div(total_months, 12)
    month = rem(total_months, 12) + 1
    day = min(date.day, Date.days_in_month(Date.new!(year, month, 1)))
    Date.new!(year, month, day)
  end

  defp before_end?(dt, rule, range_end) do
    within_range = DateTime.compare(dt, range_end) != :gt

    within_until =
      case rule[:until] do
        nil -> true
        until -> DateTime.compare(dt, until) != :gt
      end

    within_range and within_until
  end

  # An occurrence belongs to the range when it starts inside it, or started
  # before it and is still running when it begins: a two-day occurrence read
  # over its second day still holds that day.
  defp overlaps?(dt, length, {range_start, range_end}) do
    DateTime.compare(dt, range_end) != :gt and
      (DateTime.compare(dt, range_start) != :lt or
         DateTime.compare(ends_at(dt, length), range_start) == :gt)
  end

  defp excluded?(dt, %{days: days, instants: instants}) do
    MapSet.member?(days, DateTime.to_date(dt)) or
      MapSet.member?(instants, DateTime.to_unix(dt))
  end
end
