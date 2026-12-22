defmodule TymeslotWeb.Dashboard.PaymentsSettings.SettleOnly do
  @moduledoc """
  The payments screen for a host settling up without payments access
  (`MeetingPayments.payments_access/2` answering `:settle_only`): why
  payments are limited, a Stripe restriction with its reason and Check again
  (a restricted account can block the refunds still owed), the recent
  payments with their Refund buttons, and disconnect.

  Stateless function component rendered by `PaymentsSettingsComponent`
  below the outstanding refunds card, in place of everything that takes a
  payment or changes a price. The table and its Refund buttons need an
  onboarded account to refund from, as on the full screen; without one the
  outstanding refunds card already points at Stripe.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  import TymeslotWeb.Dashboard.PaymentsSettings.DisconnectZone, only: [disconnect_zone: 1]
  import TymeslotWeb.Dashboard.PaymentsSettings.PaymentsTable, only: [payments_table: 1]

  import TymeslotWeb.Dashboard.PaymentsSettings.StatusCard,
    only: [status_card: 1, needs_onboarding?: 1, restricted?: 1]

  attr :access_message, :string, default: nil, doc: "why the host may not take payments"
  attr :account, :map, default: nil
  attr :payments, :list, required: true
  attr :timezone, :string, required: true
  attr :time_format, :string, required: true
  attr :checking, :boolean, default: false, doc: "A status check with Stripe is in flight"
  attr :myself, :any, required: true

  @spec settle_only(map()) :: Phoenix.LiveView.Rendered.t()
  def settle_only(assigns) do
    assigns = assign(assigns, :still_offered, still_offered(assigns.account))

    ~H"""
    <div id="payments-settle-only" class="space-y-8">
      <.info_box :if={@access_message || @still_offered} variant={:info}>
        {@access_message}
        <span :if={@still_offered}>{@still_offered}</span>
      </.info_box>

      <.status_card
        :if={@account && restricted?(@account)}
        account={@account}
        checking={@checking}
        myself={@myself}
      />

      <.payments_table
        :if={@account && not needs_onboarding?(@account)}
        payments={@payments}
        account={@account}
        timezone={@timezone}
        time_format={@time_format}
        myself={@myself}
      />

      <.disconnect_zone
        :if={@account && @account.provider_account_id}
        settle_only
        myself={@myself}
      />
    </div>
    """
  end

  # The notice names only what the sections below it offer: the table needs
  # an onboarded account, so an account still onboarding has only its
  # disconnect, and without an account the outstanding refunds card is the
  # host's only route.
  defp still_offered(nil), do: nil

  defp still_offered(account) do
    if needs_onboarding?(account) do
      dgettext("dashboard_payments", "You can still disconnect Stripe.")
    else
      dgettext(
        "dashboard_payments",
        "You can still refund the payments you have taken and disconnect Stripe."
      )
    end
  end
end
