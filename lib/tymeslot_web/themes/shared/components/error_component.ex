defmodule TymeslotWeb.Themes.Shared.Components.ErrorComponent do
  @moduledoc """
  Shared readiness notice, rendered by every theme in place of the booking flow
  when the organiser cannot take bookings yet.

  It faces the public, so it carries the explanation and nothing else: no reason
  code, no retry affordance, since nothing a booker can do changes the
  organiser's setup. Its last line speaks to the organiser, so it keeps the
  usual form of address (`Tymeslot.AddressForm`) on a page that uses the other
  for guests.

  Styled with its own `readiness-notice-*` classes from
  `assets/css/scheduling/shared/layout.css`, the way `AwaitingPayment` is. The
  theme bundles are compiled independently of `app.css`, so the core's
  dashboard components cannot be borrowed here: `glass_morphism_card` renders a
  `.glass-morphism-card` that only Quill defines, which left Rhythm showing bare
  text over its background video.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AddressForm

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok, assign(socket, assigns)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div class="readiness-notice-container" data-testid="readiness-notice">
      <div class="readiness-notice-card">
        <div class="readiness-notice-icon" aria-hidden="true">
          <.icon name="hero-no-symbol" />
        </div>
        <h1 class="readiness-notice-heading">
          {dgettext("errors", "We can't show this scheduling page yet")}
        </h1>
        <p class="readiness-notice-message">{@message}</p>
        <p class="readiness-notice-hint">
          {AddressForm.with_form(nil, &organiser_hint/0)}
        </p>
      </div>
    </div>
    """
  end

  defp organiser_hint do
    dgettext(
      "errors",
      "If you are the organiser, please connect a calendar in your dashboard."
    )
  end
end
