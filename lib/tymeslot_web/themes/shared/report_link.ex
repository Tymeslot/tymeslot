defmodule TymeslotWeb.Themes.Shared.ReportLink do
  @moduledoc """
  When a booking page shows the abuse report link (`Components.LegalLinks`):
  on what the visitor lands on, and not once they move past it, so the link
  stays off the steps where they are deciding to book.

  The address decides where that is: the overview, the calendar of a meeting
  type's own link, the length of a type offering several, or, for an address
  copied partway through a booking, wherever that booking was.
  `assign_landing/1` records how far on the page opened, and the link shows
  until the visitor is past it. The journey's first moment that asks for
  something always shows it, so a visitor who goes back to the overview finds
  it there.

  How far a page is counts the details as a place of their own, since a
  journey may ask for them on the moment that picks the time.

  The page's address follows the visitor's choices, so a socket that
  reconnects mounts on an address it wrote itself. Such a rejoin has no
  landing on a visit through the overview, nor with a time already picked, or
  the link would come back where the visitor had left it behind. Opening the
  same address afresh is a landing like any other, since it may have been
  shared.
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
    if SubmitClock.rejoined?(socket) and (via_overview?(assigns) or slot_known?(assigns)),
      do: nil,
      else: position(assigns)
  end

  @doc """
  Whether the page shows the link now. Always true on a page without a
  journey.
  """
  @spec show?(map()) :: boolean()
  def show?(%{journey: %Journey{}} = assigns),
    do: first_asking?(assigns) or at_landing?(assigns)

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
