defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.AccountPanel do
  @moduledoc """
  Setup for sending through a Google or Microsoft account: what connecting one
  does, and the button that goes to the provider.

  Stateless function component rendered by `View` while an account is the
  chosen method. The button pushes `connect_account` to `@myself`.

  Google requires an app to say how it uses the access it asks for, right where
  it asks; its panel does so beside the button.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.EmailSending.{AccountProvider, Settings}
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.ErrorMessages

  attr :settings, Settings, default: nil, doc: "the saved identity, of any method"
  attr :method, :atom, required: true, values: [:google, :microsoft]
  attr :verified, :boolean, required: true
  attr :pending, :boolean, required: true, doc: "whether the account is being switched on"
  attr :myself, :any, required: true

  @google_policy_url "https://developers.google.com/terms/api-services-user-data-policy"

  @spec account_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def account_panel(assigns) do
    assigns =
      assign(assigns,
        provider: AccountProvider.name(assigns.method),
        google_policy_url: @google_policy_url
      )

    ~H"""
    <div id={"#{@method}-sending"} class="flex flex-col gap-6">
      <p :if={saved_smtp?(@settings)} class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Connecting an account replaces your saved SMTP identity and deletes its credentials."
        )}
      </p>
      <p class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Tymeslot asks %{provider} only for permission to send email as you and to see your name and address. It cannot read your mailbox.",
          provider: @provider
        )}
      </p>
      <p class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Connecting sends a test message to your verified account email. If that fails, your current settings stay as they are."
        )}
      </p>
      <p :if={@method == :google} id="google-limited-use" class="text-sm text-tymeslot-600">
        {dgettext(
          "dashboard_email_sending",
          "Tymeslot uses this access only to send your booking emails and test messages. Its use and transfer of information received from Google APIs adheres to the Google API Services User Data Policy, including the Limited Use requirements."
        )}
        <a
          href={@google_policy_url}
          target="_blank"
          rel="noopener noreferrer"
          class="font-medium text-turquoise-700 underline"
        >
          {dgettext("dashboard_email_sending", "Read Google's policy")}
        </a>
      </p>
      <.info_box :if={!@verified} variant={:error} spacing={:stacked}>
        {ErrorMessages.message(:unverified_user, @method)}
      </.info_box>
      <.action_button
        id={"#{@method}-connect"}
        class="self-start"
        disabled={@pending or !@verified}
        phx-click="connect_account"
        phx-target={@myself}
      >
        <%= if connected?(@settings, @method) do %>
          {dgettext("dashboard_email_sending", "Connect again")}
        <% else %>
          {dgettext("dashboard_email_sending", "Connect %{provider} account", provider: @provider)}
        <% end %>
      </.action_button>
    </div>
    """
  end

  defp connected?(settings, method), do: match?(%Settings{method: ^method}, settings)
  defp saved_smtp?(settings), do: match?(%Settings{method: :smtp}, settings)
end
