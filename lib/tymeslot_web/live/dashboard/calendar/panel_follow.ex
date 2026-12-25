defmodule TymeslotWeb.Dashboard.Calendar.PanelFollow do
  @moduledoc """
  Keeps the side panel on its event when a window load no longer holds it.

  A write to a whole series drops the series' cached rows, whoever made it,
  and the sync that brings them back gives each occurrence a new row, and
  often a new uid. The panel then holds an event nothing addresses any more,
  or whose uid is another date's by now. So `refresh/2` looks for its
  occurrence again (`Changes.find_rewritten/1`): once the series is back the
  panel goes on from the new row, and until then its event is marked
  `:awaiting_sync`, which refuses every change to it (`EditGuard`).

  A question the panel is waiting on (which events of the series, which
  guest to remove) follows it, so the answer lands on the date it was asked
  about.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EventPayload

  @type socket :: Phoenix.LiveView.Socket.t()

  @prompts [:series_prompt, :delete_prompt, :series_move_prompt]

  @doc """
  Brings the panel in line with a window just loaded. `shown` is its event as
  the window before showed it (`current_event/1` of
  `TymeslotWeb.Dashboard.Calendar.PanelState`), a change made on the grid
  included.
  """
  @spec refresh(socket(), map() | nil) :: socket()
  def refresh(%{assigns: %{panel: %{mode: :edit} = panel} = assigns} = socket, %{} = shown) do
    if is_map_key(assigns.events_by_id, panel.event_id),
      do: socket,
      else: find_again(socket, panel, in_series(shown, panel.event))
  end

  def refresh(socket, _no_panel), do: socket

  # Where the panel's own write left it is kept on the panel's event alone.
  defp in_series(shown, %{written_series: {_kind, _id} = series}),
    do: Map.put(shown, :written_series, series)

  defp in_series(shown, _event), do: shown

  defp find_again(socket, panel, event) do
    case Changes.find_rewritten(event) do
      :kept -> socket
      :gone -> show(socket, panel, Map.put(event, :awaiting_sync, true))
      {:ok, row} -> show(socket, found(panel, event), row)
    end
  end

  # An update held for the guests goes out before their series' rows are dropped,
  # so none is held for the new row. The entry they hold is known from the panel's own write alone: a series
  # written from another of its dates may have moved it.
  defp found(panel, event) do
    entry = if Map.get(event, :written_series), do: panel.guest_entry

    %{panel | guests_pending: false, held_until: nil, hold_watch: nil, guest_entry: entry}
  end

  defp show(socket, %{event_id: from} = panel, event) do
    to = EventPayload.id(event)

    @prompts
    |> Enum.reduce(socket, &follow_prompt(&2, &1, from, event))
    |> follow_removal(from, to)
    |> assign(:panel, %{panel | event_id: to, event: event})
  end

  defp follow_prompt(socket, key, from, event) do
    with %{event: %{} = asked_about} = prompt <- socket.assigns[key],
         ^from <- EventPayload.id(asked_about) do
      assign(socket, key, %{prompt | event: event})
    else
      _another_or_none -> socket
    end
  end

  defp follow_removal(socket, from, to) do
    case socket.assigns.remove_guest_prompt do
      %{event_id: ^from} = prompt ->
        assign(socket, :remove_guest_prompt, %{prompt | event_id: to})

      _another_or_none ->
        socket
    end
  end
end
