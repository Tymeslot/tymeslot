defmodule TymeslotWeb.Dashboard.PaymentsSettings.StripeConsent do
  @moduledoc """
  Sends the browser to Stripe's authorisation page from the payments
  settings. The account the host picks there receives the money of every paid
  booking, so it needs a recent sign-in (`Tymeslot.Auth.RecentAuth`); a
  refusal hands over to `ConfirmIdentityComponent.request/2`, which connects
  once the host has confirmed.

  The redirect itself is the owning LiveView's, on
  `{:external_redirect, url}`.
  """
  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  require Logger

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Helpers.PaymentsAccessMessage
  alias TymeslotWeb.Live.Shared.Flash

  @doc """
  Starts connecting a Stripe account for the socket's user, on the payments
  component's `connect_stripe` event. `:connecting` stays set on success, so
  the button shows it is busy until the browser has left for Stripe.
  """
  @spec connect(Socket.t()) :: Socket.t()
  def connect(socket) do
    %{current_user: user, session_token: session_token} = socket.assigns

    case MeetingPayments.start_onboarding(user, session_token: session_token) do
      {:ok, %{url: url}} ->
        send(self(), {:external_redirect, url})
        assign(socket, :connecting, true)

      {:error, :reauthentication_required} ->
        ConfirmIdentityComponent.request(socket, {"connect_stripe", %{}})

      {:error, reason} ->
        Logger.warning("Stripe Connect onboarding could not be started",
          user_id: user.id,
          reason: LogFormat.reason(reason)
        )

        Flash.error(error_message(reason))
        socket
    end
  end

  defp error_message(:oauth_not_configured),
    do:
      dgettext(
        "dashboard_payments",
        "Stripe payments are not fully set up on this server. Please contact the administrator."
      )

  defp error_message(:already_connected),
    do: dgettext("dashboard_payments", "A Stripe account is already connected.")

  defp error_message(reason) do
    PaymentsAccessMessage.for_reason(reason) ||
      dgettext("dashboard_payments", "Could not start Stripe connection. Please try again.")
  end
end
