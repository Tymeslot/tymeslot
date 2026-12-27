defmodule Tymeslot.CalendarGrid.IcsImport.RuleCost do
  @moduledoc """
  What following a repeat rule from one start to another costs, worked out from
  the rule alone, so an import can refuse a file before following any of its
  rules. Part of `Tymeslot.CalendarGrid.IcsImport`.
  """

  alias Tymeslot.Integrations.Calendar.Recurrence.RRule

  @period_days %{daily: 1, weekly: 7, monthly: 31, yearly: 366}

  # The expander steps a period or so beyond either end of a range.
  @spare_periods 3

  # A day the rule passes over costs a small part of one it makes a start on,
  # whose time has to be found in the event's zone.
  @days_per_start 100

  @doc """
  The cost of following `rule` from `from` to `to`, in starts: at least as
  many as it makes, and a small part for the days it passes over.
  """
  @spec starts(RRule.t(), Date.t() | DateTime.t(), Date.t() | DateTime.t()) :: pos_integer()
  def starts(%RRule{} = rule, from, to) do
    days = max(days(from, to), 0)
    periods = div(days, period_days(rule.freq) * rule.interval) + @spare_periods

    at_most(periods * starts_per_period(rule), rule.count) + div(days, @days_per_start) + 1
  end

  @doc "The days two listed dates may lie apart and still cost less to follow `rule` across."
  @spec worth_joining_days(RRule.t()) :: pos_integer()
  def worth_joining_days(%RRule{freq: freq}), do: @spare_periods * period_days(freq)

  @doc "The whole days from one start to another."
  @spec days(Date.t() | DateTime.t(), Date.t() | DateTime.t()) :: integer()
  def days(%Date{} = from, %Date{} = to), do: Date.diff(to, from)
  def days(%DateTime{} = from, %DateTime{} = to), do: DateTime.diff(to, from, :day)

  defp starts_per_period(%RRule{by_day: nil, by_month_day: nil, by_month: nil}), do: 1
  defp starts_per_period(%RRule{freq: freq}), do: period_days(freq)

  defp period_days(freq), do: Map.fetch!(@period_days, freq)

  defp at_most(starts, nil), do: starts
  defp at_most(starts, count) when is_integer(count), do: min(starts, count)
end
