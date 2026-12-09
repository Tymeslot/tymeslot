defmodule TymeslotWeb.MeetingCalendarHTML do
  @moduledoc """
  The pages `TymeslotWeb.MeetingCalendarController` answers with when it
  cannot hand over a calendar entry, on the card the other pages reached from
  an email link use (`TymeslotWeb.Components.Shared.TokenPage`).
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias TymeslotWeb.Components.Shared.TokenPage

  @doc """
  Shown for a link naming no meeting that can be added to a calendar right
  now: cancelled, moved, still awaiting the host's approval, or unknown. The
  page does not say which, so it reveals nothing about which meetings exist.
  """
  attr :legal_links, :map, default: nil
  @spec unavailable(map()) :: Phoenix.LiveView.Rendered.t()
  def unavailable(assigns) do
    ~H"""
    <TokenPage.shell legal_links={@legal_links}>
      <div class="mx-auto flex h-16 w-16 items-center justify-center rounded-token-full bg-tymeslot-100 text-tymeslot-500">
        <.icon name="hero-calendar-days" class="h-9 w-9" />
      </div>
      <h1 class="mt-6 text-token-2xl font-bold text-tymeslot-800">
        {dgettext("booking_manage", "This meeting can't be added to a calendar")}
      </h1>
      <p class="mt-2 text-token-base text-tymeslot-600">
        {dgettext(
          "booking_manage",
          "It may have been cancelled or moved to another time, or it may still be waiting for the host to confirm it. The most recent email about this meeting has the current details."
        )}
      </p>
    </TokenPage.shell>
    """
  end

  @doc "Shown when the visitor has made too many requests in a short window."
  @spec too_many_requests(map()) :: Phoenix.LiveView.Rendered.t()
  def too_many_requests(assigns), do: TokenPage.too_many_requests(assigns)
end
