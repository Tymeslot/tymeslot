defmodule TymeslotWeb.Themes.Shared.ReportLink do
  @moduledoc """
  When a booking page shows the abuse report link (`Components.LegalLinks`):
  on what the visitor lands on, and not once they move past it, so the link
  stays off the steps where they are deciding to book.

  A visit through the overview shows it on the journey's first moment that
  asks for something. A meeting type's own link opens further on, on a moment
  the address decides: the calendar, the length of a type offering several,
  or the details when the address carries a day and a time. `assign_landing/1`
  records how far that is, and the link shows until the visitor is past it.

  How far a page is counts the details as a place of their own, since a
  journey may ask for them on the moment that picks the time.

  The page's address follows the visitor's choices, so a socket that
  reconnects mounts on an address it wrote itself: a rejoin with a time
  already picked has no landing, or the link would come back beside the
  details. Opening such an address afresh is a landing like any other, since
  it may have been shared.
  """

  import Phoenix.Component, only: [assign_new: 3]

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.Live.Shared.SubmitClock
  alias TymeslotWeb.Themes.Shared.Journey
  alias TymeslotWeb.Themes.Shared.Journey.Progress

  @doc """
  Records where the page opened, once its address is applied. Later calls
  keep the first landing.
  """
  @spec assign_landing(Socket.t()) :: Socket.t()
  def assign_landing(socket),
    do: assign_new(socket, :report_link_landing, fn -> landing(socket) end)

  defp landing(%{assigns: assigns} = socket) do
    if SubmitClock.rejoined?(socket) and slot_known?(assigns), do: nil, else: position(assigns)
  end

  @doc """
  Whether the page shows the link now. Always true on a page without a
  journey.
  """
  @spec show?(map()) :: boolean()
  def show?(%{journey: %Journey{}} = assigns),
    do: first_asking?(assigns) or (not via_overview?(assigns) and at_landing?(assigns))

  def show?(_no_journey), do: true

  defp first_asking?(%{journey: %Journey{moments: moments}} = assigns) do
    case Enum.find(moments, &(&1.collects != [])) do
      %{key: key} -> key == assigns[:current_state]
      nil -> false
    end
  end

  defp via_overview?(assigns), do: assigns[:entered_via_overview] == true

  defp at_landing?(assigns) do
    now = position(assigns)
    landing = assigns[:report_link_landing]

    is_tuple(now) and is_tuple(landing) and now <= landing
  end

  # The current moment's place in the journey, then whether it shows the
  # details, so positions compare in the order a booking passes them; nil on
  # an outcome.
  defp position(%{journey: %Journey{moments: moments}} = assigns) do
    case Enum.find_index(moments, &(&1.key == assigns[:current_state])) do
      nil -> nil
      index -> {index, Progress.collecting_now?(assigns, :attendee) and slot_known?(assigns)}
    end
  end

  defp slot_known?(assigns), do: Journey.fact!(:slot).known?(assigns)
end
