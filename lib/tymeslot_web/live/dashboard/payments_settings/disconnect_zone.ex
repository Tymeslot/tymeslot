defmodule TymeslotWeb.Dashboard.PaymentsSettings.DisconnectZone do
  @moduledoc """
  The "Disconnect Stripe" card.

  Stateless function component rendered by `PaymentsSettingsComponent`, and
  by `SettleOnly` for a host without payments access. Its button dispatches
  `open_disconnect_modal` to the parent component (`@myself`), which asks
  for confirmation in `DisconnectModal`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  attr :myself, :any, required: true

  @spec disconnect_zone(map()) :: Phoenix.LiveView.Rendered.t()
  def disconnect_zone(assigns) do
    ~H"""
    <.detail_card title={dgettext("dashboard_payments", "Disconnect Stripe")}>
      <p class="text-token-sm text-tymeslot-700 mb-3">
        {dgettext(
          "dashboard_payments",
          "Disconnect your Stripe account from Tymeslot. Existing payments remain visible. New paid bookings will fail until you reconnect."
        )}
      </p>
      <.action_button
        variant={:danger_soft}
        phx-click="open_disconnect_modal"
        phx-target={@myself}
      >
        {dgettext("dashboard_payments", "Disconnect Stripe")}
      </.action_button>
    </.detail_card>
    """
  end
end
