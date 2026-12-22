defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.MicrosoftPanel do
  @moduledoc """
  Setup for sending through a Microsoft account: what connecting one does, and
  the button that goes to Microsoft.

  Stateless function component rendered by `View` while Microsoft is the chosen
  method. The button pushes `connect_microsoft` to `@myself`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.EmailSending.Settings
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.ErrorMessages

  attr :settings, Settings, default: nil, doc: "the saved identity, of either method"
  attr :verified, :boolean, required: true
  attr :pending, :boolean, required: true, doc: "whether the account is being switched on"
  attr :myself, :any, required: true

  @spec microsoft_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def microsoft_panel(assigns) do
    ~H"""
    <div id="microsoft-sending" class="flex flex-col gap-6">
      <p :if={saved_smtp?(@settings)} class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Connecting an account replaces your saved SMTP identity and deletes its credentials."
        )}
      </p>
      <p class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Tymeslot asks Microsoft only for permission to send email as you and to see your name and address. It cannot read your mailbox."
        )}
      </p>
      <p class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Connecting sends a test message to your verified account email. If that fails, your current settings stay as they are."
        )}
      </p>
      <.info_box :if={!@verified} variant={:error} spacing={:stacked}>
        {ErrorMessages.message(:unverified_user, :microsoft)}
      </.info_box>
      <.action_button
        id="microsoft-connect"
        class="self-start"
        disabled={@pending or !@verified}
        phx-click="connect_microsoft"
        phx-target={@myself}
      >
        <%= if connected?(@settings) do %>
          {dgettext("dashboard_email_sending", "Connect again")}
        <% else %>
          {dgettext("dashboard_email_sending", "Connect Microsoft account")}
        <% end %>
      </.action_button>
    </div>
    """
  end

  defp connected?(settings), do: match?(%Settings{method: :microsoft}, settings)
  defp saved_smtp?(settings), do: match?(%Settings{method: :smtp}, settings)
end
