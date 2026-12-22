defmodule TymeslotWeb.Dashboard.Availability.ClosedWindowWarning do
  @moduledoc """
  The warning that a minimum notice leaves nothing to book inside the booking
  window (`Tymeslot.Availability.Schedules.notice_closes_window?/2`).

  Shown by the schedule's policy card and by the meeting type editor, which
  passes the rules in effect for the type, its own or its schedule's. Renders
  nothing while the two rules leave times to book.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Availability.Schedules

  attr :notice_hours, :integer, required: true
  attr :window_days, :integer, required: true

  @spec closed_window_warning(map()) :: Phoenix.LiveView.Rendered.t()
  def closed_window_warning(assigns) do
    ~H"""
    <.info_box
      :if={Schedules.notice_closes_window?(@notice_hours, @window_days)}
      variant={:warning}
      spacing={:stacked}
      role="status"
      data-testid="closed-window-warning"
    >
      {dgettext(
        "dashboard_availability_policy",
        "No times can be booked: the minimum notice is as long as the booking window or longer. Shorten the notice or let people book further ahead."
      )}
    </.info_box>
    """
  end
end
