defmodule TymeslotWeb.Themes.Shared.Components.RetryAvailability do
  @moduledoc """
  The "Try again" button inside every notice that says the free times could
  not be loaded.

  It sends the canonical `retry_availability`, which asks again for the
  month, the day and the week that failed (`Journey.Facts.Slot`). A calendar
  that was only slow is usually read by then
  (`Tymeslot.Availability.Offer.HostCalendar`).

  It takes its colour and its size from the notice around it, so it needs no
  styling per theme (`.retry-availability` in
  `assets/css/scheduling/shared/utilities.css`).
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage

  attr :target, :any, required: true

  attr :message, :string,
    default: nil,
    doc:
      "the failure the notice shows; one that trying again cannot mend " <>
        "(`BookingErrorMessage.retry_helps?/1`) renders no button"

  attr :rest, :global, doc: "such as `data-alternate`, on a copy for another screen size"

  @spec retry_availability(map()) :: Phoenix.LiveView.Rendered.t()
  def retry_availability(assigns) do
    ~H"""
    <button
      :if={BookingErrorMessage.retry_helps?(@message)}
      type="button"
      class="retry-availability"
      data-testid="retry-availability"
      phx-click="retry_availability"
      phx-target={@target}
      {@rest}
    >
      {dgettext("booking", "Try again")}
    </button>
    """
  end
end
