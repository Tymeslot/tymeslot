defmodule TymeslotWeb.Dashboard.PaymentsSettings.ConnectCta do
  @moduledoc """
  Call-to-action shown when the host has no Stripe connect account yet.

  Stateless function component rendered by `PaymentsSettingsComponent`, whose
  `connect_stripe` event sends the host to Stripe's authorisation page.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  attr :myself, :any, required: true, doc: "The payments component, which starts the connection"
  attr :connecting, :boolean, default: false, doc: "The browser is on its way to Stripe"

  @spec connect_cta(map()) :: Phoenix.LiveView.Rendered.t()
  def connect_cta(assigns) do
    ~H"""
    <.detail_card title={dgettext("dashboard_payments", "Connect Stripe")}>
      <p class="text-tymeslot-700 mb-6">
        {dgettext(
          "dashboard_payments",
          "Connect your Stripe account, or create one, to charge for meetings. Money goes directly to your Stripe account."
        )}
      </p>
      <.loading_button
        id="stripe-connect-start"
        variant={:primary}
        class="w-full sm:w-auto"
        loading={@connecting}
        loading_text={dgettext("dashboard_payments", "Connecting…")}
        phx-click="connect_stripe"
        phx-target={@myself}
      >
        {dgettext("dashboard_payments", "Connect Stripe")}
      </.loading_button>
    </.detail_card>
    """
  end
end
