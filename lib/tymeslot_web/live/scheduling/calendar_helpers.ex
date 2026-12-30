defmodule TymeslotWeb.Live.Scheduling.CalendarHelpers do
  @moduledoc """
  Calendar positioning and navigation for the scheduling flow.

  Positions the calendar on a date (`anchor_on/2`, the one place the month and
  week are set from a date), on the first day the minimum notice leaves open
  (`anchor_on_opening_day/1`) or on
  the day they have chosen (`anchor_on_selection/1`), or on a day on the
  booker's behalf (`land_on/2`); can tell whether the calendar is still where
  the page left it (`untouched?/1`), and which week it landed the booker on
  (`landing_week/1`), and move back there (`return_to_landing/1`); and handles
  week and month navigation, which move the visible window and refetch
  availability when the month changes. The day data the calendars render is
  built by `CalendarDays`.
  """

  alias Phoenix.Component
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.DateTimeUtils
  alias TymeslotWeb.Live.Scheduling.AvailabilityHelpers

  import Component, only: [assign: 2, assign: 3]

  @doc """
  Opens the calendar on the first day the minimum notice (`:min_notice_hours`)
  leaves open, which is the booker's today when there is none: the month and
  the week that contain it, in `:user_timezone`, the week starting on
  `:week_start`. A host who asks for weeks of notice is thus not met by weeks
  of unavailable days, and `NextAvailable` searches from where the bookable
  days begin.

  Never past the last day of the booking window, so a notice as long as the
  window still opens on a month the arrows reach.

  Also records the booker's today as `:calendar_today`, and this position,
  with no day selected, as where the page left the calendar (see
  `untouched?/1`). Reads the time through `Tymeslot.Clock`.
  """
  @spec anchor_on_opening_day(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def anchor_on_opening_day(socket) do
    {opening_day, _last_day} = bookable_days(socket.assigns)

    socket
    |> assign(:calendar_today, today_for(socket.assigns))
    |> anchor_on(opening_day)
    |> assign(
      :calendar_landing,
      Map.put(calendar_window(opening_day, socket.assigns.week_start), :selected_date, nil)
    )
  end

  @doc """
  Moves the calendar onto `date` on the booker's behalf, like `anchor_on/2`,
  and records the result, with whatever day is selected, as where the page
  left the calendar.

  For the positions the page chooses itself: `NextAvailable` landing on the
  first free day, or stepping forward to look for one. A position the booker
  chose (a click, a `?date=` link) goes through `anchor_on/2`, so it never
  counts as the page's.
  """
  @spec land_on(Phoenix.LiveView.Socket.t(), Date.t()) :: Phoenix.LiveView.Socket.t()
  def land_on(socket, %Date{} = date) do
    socket = anchor_on(socket, date)
    assign(socket, :calendar_landing, calendar_position(socket.assigns))
  end

  @doc """
  Whether the calendar is still where the page left it: the day selected, the
  month and the week are exactly the ones `anchor_on_opening_day/1` or `land_on/2`
  last set.

  Anything the booker does moves one of them: a click selects another day, a
  `?date=` link selects one the page did not, and the arrows move the month or
  the week. A booker who clicks the very day the page picked for them leaves it
  untouched; the page's choice and theirs agree, so nothing is lost by either
  reading.
  """
  @spec untouched?(map()) :: boolean()
  def untouched?(assigns) do
    case assigns[:calendar_landing] do
      %{} = landing -> landing == calendar_position(assigns)
      _never_placed -> false
    end
  end

  defp calendar_position(assigns) do
    assigns
    |> Map.take([:current_year, :current_month, :current_week_start])
    |> Map.put(:selected_date, blank_to_nil(assigns[:selected_date]))
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  @doc """
  The week the page landed the booker on when it picked their first free day
  (`land_on/2`, from `NextAvailable`), or nil when it landed on no day: before
  the month's availability arrives, when no day was free, or when the booker
  had chosen a day already (a `?date=` link, an earlier visit) or moved to
  another month or week before it arrived.
  """
  @spec landing_week(map()) :: Date.t() | nil
  def landing_week(%{calendar_landing: %{selected_date: day, current_week_start: %Date{} = week}})
      when is_binary(day) and day != "",
      do: week

  def landing_week(_assigns), do: nil

  @doc """
  Moves the month and the week back to where the page landed the booker
  (`landing_week/1`), leaving the selected day and time as they are; a no-op
  when it landed on no day. A move into another month drops the month's
  availability and fetches it, as week navigation does.
  """
  @spec return_to_landing(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def return_to_landing(socket) do
    case landing_week(socket.assigns) do
      nil ->
        socket

      week ->
        %{current_year: year, current_month: month} = socket.assigns.calendar_landing

        moved_month? =
          {year, month} != {socket.assigns[:current_year], socket.assigns[:current_month]}

        socket =
          assign(socket, current_year: year, current_month: month, current_week_start: week)

        if moved_month? do
          socket
          |> assign(
            month_availability_map: nil,
            month_availability_error: nil,
            availability_status: :not_loaded
          )
          |> AvailabilityHelpers.fetch_month_availability_async()
        else
          socket
        end
    end
  end

  @doc """
  Moves the calendar onto `date`: its month, and the week that contains it,
  starting on the socket's `:week_start` (`:monday` or `:sunday`).

  Every code path that positions the calendar on a date goes through here
  (the opening day, a chosen or linked day, the day `NextAvailable` lands on), so the
  month grid and the week strips can never disagree about where they are.
  """
  @spec anchor_on(Phoenix.LiveView.Socket.t(), Date.t()) :: Phoenix.LiveView.Socket.t()
  def anchor_on(socket, %Date{} = date),
    do: assign(socket, calendar_window(date, socket.assigns.week_start))

  defp calendar_window(date, week_start) do
    %{
      current_year: date.year,
      current_month: date.month,
      current_week_start: Date.beginning_of_week(date, week_start)
    }
  end

  @doc """
  Opens the calendar for an arrival at the schedule step.

  A chosen day, whether linked (`?date=`) or left by an earlier visit to the
  step, opens its own month and week when the booker can book it: from the
  first day the minimum notice leaves open (`:min_notice_hours`) to the last
  day of `:booking_window_days`, both inclusive, in `:user_timezone`. These are
  the bounds `Availability.Calculate` greys days out by. A day outside them is
  dropped together with its time, so the calendar opens where the bookable days
  begin and `NextAvailable` lands the booker on a real day, instead of keeping a
  selection they cannot book. With no day chosen this is
  `anchor_on_opening_day/1`.
  """
  @spec anchor_on_selection(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def anchor_on_selection(socket) do
    socket = anchor_on_opening_day(socket)

    case chosen_day(socket.assigns) do
      {:bookable, date} -> anchor_on(socket, date)
      :none -> socket
      :out_of_window -> assign(socket, selected_date: nil, selected_time: nil)
    end
  end

  @doc """
  Whether the selected day lies outside the booking window as the booker's
  timezone, `:user_timezone`, now has it: before the first day the minimum
  notice leaves open there, or past the window's last day. The same bounds
  `anchor_on_selection/1` drops a day by.

  After a change of timezone a day the booker could book can be one they no
  longer can: their today moved on to the next date. Another meeting type can
  ask for more notice or take bookings less far ahead. No day selected is
  never outside the window.
  """
  @spec selection_out_of_window?(map()) :: boolean()
  def selection_out_of_window?(assigns), do: chosen_day(assigns) == :out_of_window

  defp today_for(assigns), do: visitor_today(timezone(assigns))

  defp timezone(assigns), do: assigns[:user_timezone] || Profiles.get_default_timezone()

  @doc """
  The date it is now in the visitor's `timezone`, read through `Tymeslot.Clock`
  so it stays freezable. Blocks that say "Today" compute it live from this,
  as the month calendar does, rather than reading the `:calendar_today` the
  page recorded earlier, which a change of timezone or midnight leaves stale.
  """
  @spec visitor_today(String.t()) :: Date.t()
  def visitor_today(timezone) do
    timezone
    |> DateTimeUtils.now_in_timezone()
    |> DateTime.to_date()
  end

  defp chosen_day(%{selected_date: value} = assigns) when is_binary(value) and value != "" do
    case Date.from_iso8601(value) do
      {:ok, date} ->
        if within_window?(date, bookable_days(assigns)),
          do: {:bookable, date},
          else: :out_of_window

      {:error, _reason} ->
        :out_of_window
    end
  end

  defp chosen_day(_assigns), do: :none

  defp within_window?(date, {first, last}) do
    not Date.before?(date, first) and (is_nil(last) or not Date.after?(date, last))
  end

  # The first and last date the booker can book, in their timezone. The first
  # is where the minimum notice ends, but never past the last. No window
  # assigned (no organiser resolved) leaves the last nil; the schedule step
  # always has one.
  defp bookable_days(assigns) do
    now = DateTimeUtils.now_in_timezone(timezone(assigns))

    notice_ends =
      now |> DateTime.add(assigns[:min_notice_hours] || 0, :hour) |> DateTime.to_date()

    case assigns[:booking_window_days] do
      days when is_integer(days) ->
        last = now |> DateTime.to_date() |> Date.add(days)
        {Enum.min([notice_ends, last], Date), last}

      _no_window ->
        {notice_ends, nil}
    end
  end

  @doc """
  Handles week navigation (prev/next).

  Advances `current_week_start` by ±7 days. When the week reached is read from
  a month other than the one loaded (`month_of_week/2`), also updates month/year
  assigns and refetches availability.
  """
  @spec handle_week_navigation(Phoenix.LiveView.Socket.t(), :prev | :next) ::
          Phoenix.LiveView.Socket.t()
  def handle_week_navigation(socket, direction) do
    offset = if direction == :next, do: 7, else: -7
    new_week_start = Date.add(socket.assigns.current_week_start, offset)

    {year, month} = month_of_week(socket.assigns, new_week_start)

    if {year, month} != {socket.assigns.current_year, socket.assigns.current_month} do
      socket
      |> assign(:current_week_start, new_week_start)
      |> assign(:current_month, month)
      |> assign(:current_year, year)
      |> assign(:month_availability_map, nil)
      |> assign(:month_availability_error, nil)
      |> assign(:availability_status, :not_loaded)
      |> AvailabilityHelpers.fetch_month_availability_async()
    else
      assign(socket, :current_week_start, new_week_start)
    end
  end

  # The month whose availability a week is read from: the one its middle day is
  # in. The week the page opened on or landed on keeps the month of that day,
  # which can be the week's other month, so that a booker back there is where
  # the page left them (`untouched?/1`).
  defp month_of_week(
         %{
           calendar_landing: %{current_week_start: week, current_year: year, current_month: month}
         },
         week
       ),
       do: {year, month}

  defp month_of_week(_assigns, week_start) do
    middle = Date.add(week_start, 3)
    {middle.year, middle.month}
  end

  @doc """
  Handles month navigation (prev/next) for a calendar paged by month.

  Moves `current_year`/`current_month` one month, drops the day and time the
  booker picked (they belong to the month being left) along with that month's
  availability, and fetches the new month's.
  """
  @spec handle_month_navigation(Phoenix.LiveView.Socket.t(), :prev | :next) ::
          Phoenix.LiveView.Socket.t()
  def handle_month_navigation(socket, direction) do
    %Date{year: year, month: month} =
      socket.assigns.current_year
      |> Date.new!(socket.assigns.current_month, 1)
      |> Date.shift(month: if(direction == :next, do: 1, else: -1))

    socket
    |> assign(
      current_year: year,
      current_month: month,
      selected_date: nil,
      selected_time: nil,
      available_slots: [],
      month_availability_map: nil,
      month_availability_error: nil,
      availability_status: :not_loaded
    )
    |> AvailabilityHelpers.fetch_month_availability_async()
  end
end
