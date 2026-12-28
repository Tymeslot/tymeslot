defmodule TymeslotWeb.Themes.Shared.Components.CalendarRefusedNotice do
  @moduledoc """
  Tells the organiser, on their own booking page, that a calendar of theirs
  is flagged for reconnection, or paused by the system so that no time can be
  checked against it, that visitors may see no times until it is reconnected,
  and where to reconnect it; or that a calendar server will not let a
  calendar of theirs be read, so that visitors see none, and where to settle
  that.

  A guest on the same page is told only that times cannot be shown
  (`BookingErrorMessage.message(:host_calendar_disconnected)`): the
  calendar's name stays with its owner. `LiveHelpers.Mount` assigns
  `:calendar_refusal` only when the viewer is the organiser,
  by their signed session or a verified preview token, and nil for
  everyone else, so this renders nothing for a guest.

  Rendered by `Shared.Components.ThemeShell.chrome/1`, on every step, and
  drawn with the owner-preview notice's styles
  (`assets/css/scheduling/shared/components/preview-notice.css`): both are
  warnings to the organiser that sit on the page background. The page around
  it is in the form of address the organiser chose for guests
  (`Tymeslot.AddressForm`); this speaks to the organiser, so it keeps the
  usual one, as the dashboard does.
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  use TymeslotWeb.Components.CoreComponents, only: [icon: 1]

  alias Tymeslot.AddressForm

  @calendars_path "/dashboard/integrations?tab=calendars"

  attr :refusal, :any,
    default: nil,
    doc:
      "`{:credentials_refused | :calendars_refused, names}` of `Calendar.booking_page_health/1`; nil renders nothing"

  @doc "Renders nothing without a `refusal`."
  @spec notice(map()) :: Phoenix.LiveView.Rendered.t()
  def notice(assigns) do
    assigns = assign(assigns, :calendars_path, @calendars_path)

    ~H"""
    <div
      :if={@refusal}
      class="preview-notice calendar-refused-notice"
      role="alert"
      data-testid="calendar-refused-notice"
    >
      <.icon name="hero-exclamation-triangle" class="preview-notice-icon" />
      <span class="preview-notice-text">
        {AddressForm.with_form(nil, fn -> text(@refusal) end)}
        <a
          href={@calendars_path}
          target="_blank"
          rel="noopener"
          class="preview-notice-link"
          data-testid="calendar-refused-reconnect"
        >
          {AddressForm.with_form(nil, fn -> action(@refusal) end)}
        </a>
      </span>
    </div>
    """
  end

  defp text({:credentials_refused, names}) do
    dngettext(
      "booking",
      "Your calendar %{names} needs reconnecting. Until you do, visitors may see no times here.",
      "Your calendars %{names} need reconnecting. Until you do, visitors may see no times here.",
      length(names),
      names: Enum.join(names, ", ")
    )
  end

  defp text({:calendars_refused, names}) do
    dgettext(
      "booking",
      "Visitors see no times here, because the calendar server refuses access to %{names}.",
      names: Enum.join(names, ", ")
    )
  end

  defp action({:credentials_refused, _names}), do: dgettext("booking", "Reconnect")
  defp action({:calendars_refused, _names}), do: dgettext("booking", "See what to do")
end
