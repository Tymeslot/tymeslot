defmodule TymeslotWeb.Dashboard.TourEventHandlers do
  @moduledoc """
  Handles the dashboard onboarding tour for `DashboardLive`.

  Owns the `tour:*` `handle_event/3` clauses and the helpers that advance,
  initialise, and dismiss the tour. `DashboardLive` delegates directly so
  the LiveView module stays focused on lifecycle and rendering.

  The socket holds only the id of the step the tour has reached. What to show
  for it is `position/1`, worked out at every render from what the dashboard is
  showing then: the setup checklist, which one step points at, can go at any
  time, closed by the host or because its last item is done.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3, update: 3]

  alias Tymeslot.Onboarding
  alias Tymeslot.Onboarding.DashboardTour
  alias TymeslotWeb.Dashboard.OnboardingChecklist

  @doc """
  Handles a `tour:<action>` event. The `action` is the portion of the event
  name after the `tour:` prefix.
  """
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("shown", _params, socket) do
    {:noreply, mark_tour_seen_once(socket)}
  end

  def handle_event("next", _params, socket) do
    {:noreply, advance_tour(socket)}
  end

  def handle_event("back", _params, socket) do
    case position(socket.assigns) do
      nil -> {:noreply, socket}
      %{previous: nil} -> {:noreply, socket}
      %{previous: previous} -> {:noreply, assign(socket, :tour_step, previous)}
    end
  end

  def handle_event("skip", _params, socket) do
    {:noreply, socket |> mark_tour_seen_once() |> assign(:tour_active, false)}
  end

  def handle_event("finish", _params, socket) do
    {:noreply, socket |> mark_tour_seen_once() |> assign(:tour_active, false)}
  end

  # The browser found nothing to point at. The step is dropped for the rest of
  # the tour, so that Back doesn't return to it. The report names its anchor, so
  # one that arrives after the tour has moved on drops nothing.
  def handle_event("skip-step", %{"anchor" => anchor}, socket) when is_binary(anchor) do
    case position(socket.assigns) do
      %{step: %{anchor: ^anchor}} ->
        {:noreply, update(socket, :tour_missing_anchors, &[anchor | &1])}

      _moved_on_or_inactive ->
        {:noreply, socket}
    end
  end

  def handle_event("viewport-too-small", _params, socket) do
    {:noreply, assign(socket, :tour_active, false)}
  end

  # Catch-all for unknown `tour:*` actions. A client pushing an unrecognised
  # event must never crash the user's own LiveView, so we no-op rather than
  # raise FunctionClauseError.
  def handle_event(_action, _params, socket) do
    {:noreply, socket}
  end

  @doc """
  Initialises tour assigns for the current action. Only the `:calendar`
  action (the dashboard's landing mode) activates the tour, and only for
  users who haven't seen it yet.
  """
  @spec assign_tour_state(Phoenix.LiveView.Socket.t(), atom()) :: Phoenix.LiveView.Socket.t()
  def assign_tour_state(socket, :calendar) do
    user = socket.assigns[:current_user]

    if user && !Onboarding.dashboard_tour_seen?(user) do
      activate_tour(socket)
    else
      deactivate_tour(socket)
    end
  end

  def assign_tour_state(socket, _other_action), do: deactivate_tour(socket)

  @doc """
  The step to show and its place in the tour, or `nil` while no tour runs.
  Takes the assigns of `DashboardLive`.
  """
  @spec position(map()) :: DashboardTour.position() | nil
  def position(%{tour_active: true} = assigns),
    do: DashboardTour.position(assigns.tour_step, tour_context(assigns))

  def position(_assigns), do: nil

  defp tour_context(assigns) do
    %{
      checklist_visible?:
        OnboardingChecklist.visible?(
          assigns.current_user,
          assigns[:integration_status] || %{},
          assigns[:profile]
        ),
      missing_anchors: assigns.tour_missing_anchors
    }
  end

  defp activate_tour(socket) do
    [first | _rest] = DashboardTour.steps(%{})
    assign(socket, tour_active: true, tour_step: first.id, tour_missing_anchors: [])
  end

  defp deactivate_tour(socket),
    do: assign(socket, tour_active: false, tour_step: nil, tour_missing_anchors: [])

  defp advance_tour(socket) do
    case position(socket.assigns) do
      nil -> socket
      %{next: nil} -> assign(socket, :tour_active, false)
      %{next: next} -> assign(socket, :tour_step, next)
    end
  end

  defp mark_tour_seen_once(socket) do
    user = socket.assigns[:current_user]

    if user && !Onboarding.dashboard_tour_seen?(user) do
      case Onboarding.mark_dashboard_tour_seen(user) do
        {:ok, updated_user} ->
          assign(socket, :current_user, updated_user)

        {:error, _changeset} ->
          # Already-marked or transient DB issue — leave the user alone but
          # still dismiss the tour to avoid loops. The next visit will re-check.
          socket
      end
    else
      socket
    end
  end
end
