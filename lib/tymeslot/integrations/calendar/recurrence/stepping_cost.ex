defmodule Tymeslot.Integrations.Calendar.Recurrence.SteppingCost do
  @moduledoc """
  What `RecurrenceExpander` goes through to follow a series over a range, beside
  the occurrences it finds there, worked out from the rule alone.

  A rule with a `COUNT` is followed from its first start, however long ago that
  was, and any rule may pass over dates it does not select. A few lines can so
  take seconds to follow and come to nothing, which a limit on occurrences does
  not see.
  """

  alias Tymeslot.Integrations.Calendar.Recurrence.RRule

  # The fewest days a period has, so that no period goes uncounted.
  @period_days %{daily: 1, weekly: 7, monthly: 28, yearly: 365}

  # The expander steps a period or so beyond either end of a range.
  @spare_periods 3

  # A date the rule passes over costs a small part of one it makes a start on,
  # whose time has to be found in the event's zone.
  @dates_per_start 10

  # A date is compared with every entry of the rule's lists. An ordinary rule
  # has no more than about this many.
  @entries_per_date 10

  @doc """
  The cost of following `rrule` over a range, in starts found: those a `COUNT`
  has it find from the first one on, and a part for each date looked at. Zero for
  a rule that cannot be read, which is not followed.

  `event` has the `:start_time` and `:end_time` of the first occurrence.
  """
  @spec starts(String.t(), map(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  def starts(rrule, event, range_start, range_end) do
    case RRule.parse(rrule) do
      {:ok, rule} ->
        dates = periods(rule, event, range_start, range_end) * dates_per_period(rule)
        comparisons = dates * max(div(entries(rule), @entries_per_date), 1)
        counted = min(dates, max(rule.count || 0, 0))

        counted + div(comparisons, @dates_per_start)

      :error ->
        0
    end
  end

  # Without a `COUNT` a rule is followed from the earliest start that can still
  # be running when the range begins.
  defp periods(%RRule{count: nil} = rule, event, range_start, range_end) do
    first = to_date(event.start_time)
    length = max(Date.diff(to_date(event.end_time || first), first), 0)
    from = Enum.max([first, Date.add(to_date(range_start), -length)], Date)

    periods_between(rule, from, to_date(range_end))
  end

  defp periods(%RRule{count: count} = rule, event, _range_start, range_end) do
    first = to_date(event.start_time)
    periods = periods_between(rule, first, to_date(range_end))

    if every_period_makes_a_start?(rule, first),
      do: min(periods, max(count, 0) + @spare_periods),
      else: periods
  end

  defp periods_between(rule, from, to) do
    days = max(Date.diff(to, from), 0)
    div(days, Map.fetch!(@period_days, rule.freq) * rule.interval) + @spare_periods
  end

  # Such a rule stops once its `COUNT` is spent, however long ago that was. One
  # this is not certain of is taken to run up to the range.
  defp every_period_makes_a_start?(%RRule{by_month: nil} = rule, first) do
    makes_dates? =
      case {rule.freq, rule.by_day, rule.by_month_day} do
        {:monthly, nil, nil} -> first.day <= 28
        {:yearly, nil, nil} -> {first.month, first.day} != {2, 29}
        {_daily_or_weekly, nil, nil} -> true
        {:weekly, _days, nil} -> true
        {:monthly, days, nil} -> Enum.any?(days, fn {nth, _day} -> (nth || 1) in -4..4 end)
        {:monthly, nil, days} -> Enum.any?(days, &(&1 in -28..28))
        _filtered -> false
      end

    makes_dates? and (rule.by_set_pos == nil or Enum.any?(rule.by_set_pos, &(&1 in [1, -1])))
  end

  defp every_period_makes_a_start?(_in_some_months, _first), do: false

  # How many dates of one period are looked at.
  defp dates_per_period(%RRule{freq: :daily}), do: 1
  defp dates_per_period(%RRule{freq: :weekly} = rule), do: size(rule.by_day, 1)

  defp dates_per_period(%RRule{by_day: nil, by_month_day: nil} = rule),
    do: size(rule.by_month, 1)

  defp dates_per_period(%RRule{freq: :monthly}), do: 31
  defp dates_per_period(%RRule{by_month: nil}), do: 366
  defp dates_per_period(%RRule{by_month: months}), do: 31 * length(months)

  defp entries(rule) do
    Enum.sum_by(
      [rule.by_day, rule.by_month_day, rule.by_month, rule.by_set_pos],
      &size(&1, 0)
    )
  end

  defp size(nil, without), do: without
  defp size(list, _without), do: length(list)

  defp to_date(%Date{} = date), do: date
  defp to_date(%DateTime{} = at), do: DateTime.to_date(at)
end
