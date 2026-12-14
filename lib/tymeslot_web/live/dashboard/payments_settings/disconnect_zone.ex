defmodule TymeslotWeb.Dashboard.PaymentsSettings.DisconnectZone do
  @moduledoc """
  The "Disconnect Stripe" card.

  Stateless function component rendered by `PaymentsSettingsComponent`, and
  by `SettleOnly` for a host without payments access. Its button dispatches
  `open_disconnect_modal` to the parent component (`@myself`), which asks
  for confirmation in `DisconnectModal`.

  `settle_only` words the card for a host without payments access, who
  takes no paid bookings and cannot connect Stripe again until access
  returns, so the full screen's warning about failing bookings would be
  wrong for them.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  attr :settle_only, :boolean,
    default: false,
    doc: "The host has no payments access (`SettleOnly`)"

  attr :myself, :any, required: true

  @spec disconnect_zone(map()) :: Phoenix.LiveView.Rendered.t()
  def disconnect_zone(assigns) do
    ~H"""
    <.detail_card title={dgettext("dashboard_payments", "Disconnect Stripe")}>
      <p class="text-token-sm text-tymeslot-700 mb-3">
        {description(@settle_only)}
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

  defp description(false) do
    dgettext(
      "dashboard_payments",
      "Disconnect your Stripe account from Tymeslot. Existing payments remain visible. New paid bookings will fail until you reconnect."
    )
  end

  defp description(true) do
    dgettext(
      "dashboard_payments",
      "Disconnect your Stripe account from Tymeslot. Your payments stay in your Stripe dashboard, but you cannot connect Stripe again until meeting payments are available to you."
    )
  end
end
