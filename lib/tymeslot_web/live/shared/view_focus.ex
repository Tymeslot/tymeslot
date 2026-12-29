defmodule TymeslotWeb.Live.Shared.ViewFocus do
  @moduledoc """
  Keyboard focus for a dashboard page that swaps one view for another in
  place, such as a list for its editor.

  The swap removes the button that was pressed, which drops the focus to the
  top of the document: a keyboard user starts again from there, and a screen
  reader says nothing of the new view. `opened/2` hands the focus to the new
  view's heading, and `closed/2` returns it to where the view was opened from.

  Call them only in answer to something the user pressed. A view opened by its
  address is a page load, which must not take the focus.
  """

  import Phoenix.LiveView, only: [push_event: 3]

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.Components.CoreComponents.Page

  @doc """
  Moves the focus to the heading of the view that opened. The heading needs the
  id and `tabindex="-1"`, which the core headings add along with an id.
  """
  @spec opened(Socket.t(), String.t()) :: Socket.t()
  def opened(socket, heading_id), do: push_event(socket, "focus", %{id: heading_id})

  @doc """
  Moves the focus to the first of `openers`, the ids of the controls the closed
  view is reached from, that is on the page and enabled, or else to the page's
  title.
  """
  @spec closed(Socket.t(), [String.t()]) :: Socket.t()
  def closed(socket, openers) do
    [id | fallbacks] = openers ++ [Page.title_id()]
    push_event(socket, "focus", %{id: id, fallbacks: fallbacks})
  end
end
