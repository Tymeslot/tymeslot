defmodule TymeslotWeb.Themes.Shared.SlotGrouping do
  @moduledoc """
  Decides how a day's slots are presented, and groups them accordingly.

  A meeting type may offer starts on a grid finer than its own duration, which
  turns a working day into around a hundred slots. Every theme's slot list
  already groups slots into parts of the day; at that density the grouping stops helping, so
  the slots are nested one level deeper, under the hour they fall in, and the
  booker opens one hour at a time.

  The decision is made here rather than in any one theme so no two can
  disagree, and so a theme renders whichever shape it is handed without
  knowing why.
  """

  alias Tymeslot.Availability.SlotKey
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  @typedoc """
  An enriched slot as the themes render it: the start time plus, on a group
  meeting type, the seats left on it. Grouping only ever reads `:time`, but it
  carries the whole map through so the seat badge survives the nesting.
  """
  @type slot :: %{required(:time) => String.t(), optional(atom()) => term()}

  @typedoc "Slots grouped by part of the day, as the themes have always rendered them."
  @type flat :: {:flat, [{String.t(), [slot()]}]}

  @typedoc "Slots grouped by part of the day, then by the hour they start in."
  @type hours :: {:hours, [{String.t(), [{0..23, [slot()]}]}]}

  @type grouping :: flat() | hours()

  # The coarsest interval that still puts three starts in an hour.
  #
  # Grouping by hour only earns the click it costs when an hour holds several
  # slots. At a 30-minute interval an hour holds two, which is the density a
  # duration-locked 30-minute meeting already shows flat, so the accordion
  # would hide a list no longer than the one it replaced; at 60 it holds one,
  # and opening an hour reveals a single time whose label repeats the button
  # that was just clicked. Both are strictly worse than the flat grid.
  #
  # A fixed interval bound rather than a slot count, because the count varies
  # with how booked up a day is: the same page would then render differently
  # from one day to the next. Slots per hour is `60 / interval`, so this rule
  # is a property of the meeting type and the length being booked, and the
  # organiser can predict it.
  #
  # On a type that offers several lengths the picker may therefore change
  # shape when the booker picks another one: `duration` here is the length
  # being booked, not the type's primary. That is intended — the picker
  # follows the grid it is picking from. Only a type left on the default
  # interval can shift at all, because an interval the organiser has set
  # explicitly is the same for every length; the meeting type form points
  # that out where the interval is chosen.
  @max_two_tier_interval 20

  @doc """
  Whether the two-tier hour picker applies.

  Two conditions, both necessary. The grid must be finer than the meeting
  itself, since an interval longer than the duration produces *fewer* slots
  than the default and belongs on the flat grid. And an hour must hold at
  least three starts (`interval <= #{@max_two_tier_interval}`), or grouping by
  hour compresses nothing and only adds a click.
  """
  @spec two_tier?(pos_integer() | nil, pos_integer() | nil) :: boolean()
  def two_tier?(interval, duration) when is_integer(interval) and is_integer(duration),
    do: interval < duration and interval <= @max_two_tier_interval

  def two_tier?(_interval, _duration), do: false

  @doc """
  The coarsest interval the two-tier picker applies to.

  Exposed so callers and tests can state the bound without copying the number.
  """
  @spec max_two_tier_interval() :: pos_integer()
  def max_two_tier_interval, do: @max_two_tier_interval

  @doc """
  Groups `slots` for display.
  """
  @spec group([slot()], pos_integer() | nil, pos_integer() | nil) :: grouping()
  def group(slots, interval_minutes, duration_minutes) do
    periods = LocalizationHelpers.group_slots_by_period(slots)

    if two_tier?(interval_minutes, duration_minutes) do
      {:hours,
       Enum.map(periods, fn {period, period_slots} -> {period, by_hour(period_slots)} end)}
    else
      {:flat, periods}
    end
  end

  @doc """
  Resolves the hour actually shown expanded.

  `nil` means the booker has not chosen, so the earliest hour holding slots
  opens: someone who just wants the next opening sees real times without
  clicking. `:none` means they collapsed it deliberately, which must not
  spring back open on the next render.
  """
  @spec effective_expanded_hour(0..23 | :none | nil, grouping()) :: 0..23 | nil
  def effective_expanded_hour(:none, _grouping), do: nil

  # A stored hour can outlive the grouping that produced it: a refetch that
  # keeps the same date (a timezone change, a lost-slot retry) can leave the
  # booker's chosen hour holding no slots at all. Treat that hour as unchosen
  # rather than rendering an expanded, empty section.
  def effective_expanded_hour(hour, {:hours, _periods} = grouping) when is_integer(hour) do
    if hour in hour_keys(grouping), do: hour, else: earliest_hour(grouping)
  end

  def effective_expanded_hour(hour, {:flat, _periods}) when is_integer(hour), do: hour

  def effective_expanded_hour(nil, {:hours, _periods} = grouping), do: earliest_hour(grouping)

  def effective_expanded_hour(nil, {:flat, _periods}), do: nil

  defp earliest_hour(grouping), do: grouping |> hour_keys() |> Enum.sort() |> List.first()

  defp hour_keys({:hours, periods}) do
    Enum.flat_map(periods, fn {_period, hours} ->
      Enum.map(hours, fn {hour, _slots} -> hour end)
    end)
  end

  @doc """
  Which hour holds `selected_time`, if any.

  Lets a theme mark the hour button that contains the pending selection even
  while collapsed, so picking a slot and then browsing a different hour
  doesn't make the selection disappear from the screen.
  """
  @spec selected_hour(grouping(), String.t() | nil) :: 0..23 | nil
  def selected_hour(_grouping, nil), do: nil
  def selected_hour({:flat, _periods}, _selected_time), do: nil

  def selected_hour({:hours, periods}, selected_time) do
    Enum.find_value(periods, fn {_period, hours} ->
      Enum.find_value(hours, fn {hour, slots} ->
        Enum.any?(slots, &(&1.time == selected_time)) && hour
      end)
    end)
  end

  @doc """
  Formats an hour as a label.

  Follows the same 12/24-hour convention as the slots themselves (via
  `LocalizationHelpers.format_time_by_locale/1`), so an hour and the times
  nested inside it can't disagree about how they read.
  """
  @spec hour_label(0..23) :: String.t()
  def hour_label(hour), do: LocalizationHelpers.format_time_by_locale(Time.new!(hour, 0, 0))

  # `group_slots_by_period/1` has already sorted within each period, and
  # `Enum.group_by/2` preserves that order, so only the hour keys need sorting.
  defp by_hour(slots) do
    slots
    |> Enum.group_by(&hour_of/1)
    |> Enum.sort_by(fn {hour, _slots} -> hour end)
  end

  defp hour_of(slot) do
    {:ok, {time, _offset}} = SlotKey.parse(slot.time)
    time.hour
  end
end
