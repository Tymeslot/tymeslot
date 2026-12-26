defmodule TymeslotWeb.Themes.Shared.PackageBooking do
  @moduledoc """
  A package on the booking page (`Tymeslot.Meetings.PackageDates`): dates the
  host fixed, which a booker takes all together.

  There is no day or time to choose, so the page shows the dates
  (`PackageParts`) where it would show a calendar. `load/1` reads them into
  `:planned_sessions` and sets the slot (`:selected_date`, `:selected_time`)
  to the first one, whatever the page's address or an earlier visit named. A
  package that cannot be booked leaves the time unset, so the page stays on
  its dates, which say why.

  A reschedule or a seat move is never one: it moves a booking already made.
  """

  import Phoenix.Component, only: [assign: 2]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias TymeslotWeb.Themes.Shared.Components.SessionList

  @doc "Whether the page is booking a package."
  @spec package?(map()) :: boolean()
  def package?(assigns) do
    SeriesSettings.package?(assigns[:meeting_type]) and
      is_nil(assigns[:reschedule_meeting_uid]) and is_nil(assigns[:reschedule_seat_token])
  end

  @doc "Whether the package on the page can be booked, as last read."
  @spec open?(map()) :: boolean()
  def open?(assigns), do: match?(%{package: %{open?: true}}, sessions(assigns))

  @doc "The start of every date on the page, in order: what a submission books."
  @spec starts(map()) :: [DateTime.t()]
  def starts(assigns), do: assigns |> spans() |> Enum.map(&elem(&1, 0))

  @doc "The start and end of every date on the page, in order: what its booker was shown."
  @spec spans(map()) :: [{DateTime.t(), DateTime.t()}]
  def spans(assigns) do
    case sessions(assigns) do
      %{entries: entries} -> Enum.map(entries, &{&1.starts_at, &1.ends_at})
      nil -> []
    end
  end

  @doc """
  A mark of the dates on the page, for its URL (`PathHandlers`): the same
  for the same dates, so a page mounted again from the URL can tell whether
  the host changed them meanwhile (`carried_change/2`). `nil` without a
  package or its dates.
  """
  @spec to_param(map()) :: String.t() | nil
  def to_param(assigns) do
    case package?(assigns) and starts(assigns) do
      [_first | _rest] = starts ->
        starts |> Enum.map(&DateTime.to_unix/1) |> :erlang.phash2() |> Integer.to_string()

      _no_dates ->
        nil
    end
  end

  @doc """
  What changed between the page whose URL gave `params` and the one just
  read: the package's dates, whether it can still be booked, or whether the
  meeting type is one at all. `nil` when nothing did, and before the dates
  are read. A time in a URL without the mark was picked on its own, so the
  type has become a package since.
  """
  @spec carried_change(map(), map()) ::
          :package_changed | :package_unavailable | :package_only | :package_ended | nil
  def carried_change(%{meeting_type: %{}} = assigns, params) do
    carried = params["package"]

    cond do
      not package?(assigns) -> if carried, do: :package_ended
      is_nil(sessions(assigns)) -> nil
      is_nil(carried) -> if params["time"], do: :package_only
      carried != to_param(assigns) -> :package_changed
      params["time"] && not open?(assigns) -> :package_unavailable
      true -> nil
    end
  end

  def carried_change(_assigns, _params), do: nil

  @doc """
  Reads the package's dates as they stand, in the booker's timezone, and
  selects the first. No calendar is read: a package's dates are the host's
  own commitments, already on it.
  """
  @spec load(Socket.t()) :: Socket.t()
  def load(%Socket{assigns: %{meeting_type: meeting_type} = assigns} = socket) do
    sessions =
      SessionList.load(meeting_type, assigns[:user_timezone] || "Etc/UTC",
        offered?: assigns[:series_offered?] == true
      )

    socket
    |> assign(
      planned_sessions: keep_focus(sessions, assigns[:planned_sessions]),
      meeting_type: %{meeting_type | package_dates_count: length(sessions.entries)},
      month_availability_map: %{},
      month_availability_error: nil,
      availability_status: :loaded,
      available_slots: [],
      loading_slots: false,
      calendar_error: nil,
      carried_time: nil
    )
    |> select_first()
  end

  @doc "Sets the slot to the package's first date, with no time while it cannot be booked."
  @spec select_first(Socket.t()) :: Socket.t()
  def select_first(%Socket{assigns: assigns} = socket) do
    case sessions(assigns) do
      %{entries: [first | _rest]} ->
        assign(socket,
          selected_date: first.date,
          selected_time: if(open?(assigns), do: first.time)
        )

      _none ->
        assign(socket, selected_date: nil, selected_time: nil)
    end
  end

  @doc """
  Forgets the slot when `previous`, the meeting type the page held, was a
  package and the one it holds now is not: the package's date was never the
  booker's pick.
  """
  @spec leave(Socket.t(), map() | nil) :: Socket.t()
  def leave(socket, previous) do
    if SeriesSettings.package?(previous) and not package?(socket.assigns),
      do: assign(socket, selected_date: nil, selected_time: nil, planned_sessions: nil),
      else: socket
  end

  @doc """
  Sends the keyboard focus to the dates on the page, so a booker brought back
  to them starts there (`PackageParts.package/1`).
  """
  @spec focus_dates(Socket.t()) :: Socket.t()
  def focus_dates(%Socket{assigns: %{planned_sessions: %{package: _package}}} = socket) do
    assign(socket,
      planned_sessions:
        Map.put(socket.assigns.planned_sessions, :focus, System.unique_integer([:positive]))
    )
  end

  def focus_dates(socket), do: socket

  # The dates of the meeting type on the page; those of a type it held before
  # say nothing about this one.
  defp sessions(%{
         meeting_type: %{id: id},
         planned_sessions: %{package: %{type_id: id}} = sessions
       }),
       do: sessions

  defp sessions(_assigns), do: nil

  # A refresh keeps the element that has the focus (its id carries `:focus`).
  defp keep_focus(sessions, %{focus: focus}), do: Map.put(sessions, :focus, focus)
  defp keep_focus(sessions, _before), do: sessions
end
