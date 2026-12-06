defmodule TymeslotWeb.Live.Scheduling.CalendarNavigation do
  @moduledoc """
  Calendar navigation boundary helpers for the scheduling flow.
  Pure functions for determining month and week navigation limits, and the
  accessible names of a month calendar's previous and next buttons.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Utils.DateTimeUtils

  @doc """
  The accessible name of a month calendar's previous (`:prev`) or next
  (`:next`) button, for a theme whose buttons show a chevron or an arrow
  rather than words. Pass it as the button's `aria-label`.
  """
  @spec month_nav_label(:prev | :next) :: String.t()
  def month_nav_label(:prev), do: dgettext("booking", "Previous month")
  def month_nav_label(:next), do: dgettext("booking", "Next month")

  @doc """
  Checks if previous month navigation should be disabled.
  """
  @spec prev_month_disabled?(integer(), integer(), String.t()) :: boolean()
  def prev_month_disabled?(current_year, current_month, user_timezone) do
    today = today_in_timezone(user_timezone)
    current_year < today.year || (current_year == today.year && current_month <= today.month)
  end

  @doc """
  Checks if next month navigation should be disabled.
  """
  @spec next_month_disabled?(integer(), integer(), String.t(), integer()) :: boolean()
  def next_month_disabled?(current_year, current_month, user_timezone, advance_booking_days) do
    {year, month} =
      if current_month == 12, do: {current_year + 1, 1}, else: {current_year, current_month + 1}

    month_beyond_window?(year, month, user_timezone, advance_booking_days)
  end

  @doc """
  Whether the month `year`/`month` lies wholly past the booking window, so no
  day of it can be booked. The forward month arrow (`next_month_disabled?/4`)
  and the first-free-day search (`NextAvailable`) both stop here, so the
  search never gives up on a month the arrow still reaches.

  Strictly after, not "not before": the last bookable date is itself bookable
  (`Availability.Calculate` disables a day only once it is `:gt`), so a month
  whose first day *is* that date still has a day to offer.
  `next_week_disabled?/3` below reads it the same way.
  """
  @spec month_beyond_window?(integer(), integer(), String.t(), integer()) :: boolean()
  def month_beyond_window?(year, month, user_timezone, advance_booking_days) do
    max_booking_date = Date.add(today_in_timezone(user_timezone), advance_booking_days)
    Date.compare(Date.new!(year, month, 1), max_booking_date) == :gt
  end

  @doc """
  Checks if previous week navigation should be disabled.
  Disabled when the previous week would end entirely before today.
  """
  @spec prev_week_disabled?(Date.t(), String.t()) :: boolean()
  def prev_week_disabled?(current_week_start, user_timezone) do
    today = today_in_timezone(user_timezone)
    prev_week_end = Date.add(current_week_start, -1)
    Date.compare(prev_week_end, today) == :lt
  end

  @doc """
  Checks if next week navigation should be disabled.
  Disabled when the next week would start entirely past the max booking date.
  """
  @spec next_week_disabled?(Date.t(), String.t(), integer()) :: boolean()
  def next_week_disabled?(current_week_start, user_timezone, advance_booking_days) do
    today = today_in_timezone(user_timezone)
    max_booking_date = Date.add(today, advance_booking_days)
    next_week_start = Date.add(current_week_start, 7)
    Date.compare(next_week_start, max_booking_date) == :gt
  end

  defp today_in_timezone(user_timezone) do
    user_timezone |> DateTimeUtils.now_in_timezone() |> DateTime.to_date()
  end
end
