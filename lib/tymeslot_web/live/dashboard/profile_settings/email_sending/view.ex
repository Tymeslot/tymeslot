defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.View do
  @moduledoc """
  Renders sending identity controls using public settings and credential-free
  values: the SMTP form here, a connected account's setup in `AccountPanel`.
  The choice between them shows only where the instance offers an account.

  Credential inputs always render empty. The browser preserves their values
  during validation; new input ids after submission or settings reload clear
  those values without retaining credentials in server state.
  SMTP configuration is rendered only while custom sending setup is open;
  the first switch-on shows the acknowledgement modal instead. An owner who
  has lost access to custom sending gets a card holding only their saved
  identity, with the actions still open to them (`@mode` `:withdrawn`).

  Outcomes are announced by their toasts, so the inline notice, error and
  delivery status carry no live-region role and a screen reader hears each
  outcome once. A visually hidden status region announces only that a test
  or a switch-on has started.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending.{AccountProvider, Settings}
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.AccountPanel
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.AcknowledgementModal
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.DeleteIdentityModal
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.ErrorMessages
  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.FormInput

  @doc """
  How much of the card the owner sees: `:full` setup, only their saved identity
  once access is `:withdrawn`, or nothing.
  """
  @spec mode(map()) :: :full | :withdrawn | :hidden
  def mode(%{settings_loaded: false}), do: :hidden
  def mode(%{available: true}), do: :full
  def mode(%{settings: %Settings{}}), do: :withdrawn
  def mode(_assigns), do: :hidden

  @doc "Renders the owner's sending setup, delivery state and lifecycle actions."
  @spec settings(map()) :: Phoenix.LiveView.Rendered.t()
  def settings(assigns) do
    assigns =
      assigns
      |> assign(:state, state(assigns))
      |> assign(:smtp_settings, FormInput.smtp_settings(assigns.settings))
      |> assign(:verified, match?(%UserSchema{verified_at: %DateTime{}}, assigns.current_user))

    ~H"""
    <div id="email-sending-settings">
      <.withdrawn_card
        :if={@mode == :withdrawn}
        settings={@settings}
        instance_enabled={@instance_enabled}
        error_message={@error_message}
        myself={@myself}
      />

      <.card
        :if={@mode == :full}
        title={dgettext("dashboard_email_sending", "Email sending")}
        title_id="email-sending-heading"
      >
        <div class="flex flex-col gap-6">
          <div id="smtp-status" data-state={@state}>
            <.setting_row
              id="use-custom-smtp"
              label={dgettext("dashboard_email_sending", "Use custom sending email")}
              description={status_description(@state, @settings)}
              control={:switch}
              checked={@custom_smtp_open}
              on_change="toggle_custom_smtp"
              target={@myself}
              aria-controls="smtp-custom-settings"
            />
          </div>

          <%!-- Each outcome is announced by its toast, so these stay out of live regions. --%>
          <.info_box :if={@notice} id="smtp-notice" variant={:success} spacing={:stacked}>
            {@notice}
          </.info_box>
          <.info_box :if={@error_message} id="smtp-error" variant={:error} spacing={:stacked}>
            {@error_message}
          </.info_box>

          <div :if={@custom_smtp_open} id="smtp-custom-settings" class="space-y-6">
            <.segmented_control
              :if={@offered_accounts != []}
              id="sending-method"
              value={to_string(@method)}
              on_change="choose_sending_method"
              param="method"
              target={@myself}
              aria_label={dgettext("dashboard_email_sending", "How to send")}
              disabled={@pending != nil}
              overflow={:wrap}
              size={:lg}
            >
              <:option
                :for={account <- @offered_accounts}
                value={to_string(account)}
                label={account_label(account)}
              />
              <:option value="smtp" label={dgettext("dashboard_email_sending", "SMTP server")} />
            </.segmented_control>

            <p :for={text <- coverage(@method)} class="text-sm text-tymeslot-600">{text}</p>

            <%!-- Only the start of a task is announced here; its outcome is the toast. --%>
            <p id="smtp-testing-announcement" role="status" class="sr-only">
              {if @state in ["testing", "switching-on"],
                do: status_title(@state, saved_method(@settings))}
            </p>

            <div
              :if={@state != "platform"}
              id="smtp-delivery-status"
              data-state={@state}
              class="rounded-token-xl bg-tymeslot-50 p-4 space-y-2"
            >
              <h3 class="text-base font-semibold text-tymeslot-900">
                {status_title(@state, saved_method(@settings))}
              </h3>
              <p :if={@settings} class="text-sm font-medium text-tymeslot-900 break-words">
                {@settings.from_name} &lt;{@settings.from_address}&gt;
              </p>
              <.info_box
                :if={@settings && @settings.enabled && @settings.last_error}
                id="smtp-delivery-error"
                variant={:error}
                spacing={:stacked}
              >
                {ErrorMessages.message(@settings.last_error, @settings.method)}
              </.info_box>
            </div>

            <AccountPanel.account_panel
              :if={@method != :smtp}
              method={@method}
              settings={@settings}
              verified={@verified}
              pending={@pending != nil}
              myself={@myself}
            />

            <p :if={@method == :smtp and !@smtp_settings} class="text-sm text-tymeslot-600">
              {smtp_setup_hint(@settings)}
            </p>

            <.form
              :if={@method == :smtp}
              for={%{}}
              id="user-smtp-form"
              class="space-y-6"
              phx-change="validate_smtp"
              phx-submit="test_and_save_smtp"
              phx-target={@myself}
              novalidate
              aria-busy={@pending != nil}
            >
              <fieldset
                id={"smtp-fields-#{@form_generation}"}
                disabled={@pending != nil}
                class="flex flex-col gap-6"
              >
                <legend class="sr-only">
                  {dgettext("dashboard_email_sending", "SMTP settings")}
                </legend>
                <div class="grid grid-cols-1 gap-6 md:grid-cols-2">
                  <.input
                    id="smtp-host"
                    name="smtp[host]"
                    value={@form_values["host"]}
                    label={dgettext("dashboard_email_sending", "SMTP hostname")}
                    errors={Map.get(@form_errors, :host, [])}
                    required
                    autocomplete="off"
                  />
                  <.select
                    id="smtp-security"
                    name="smtp[security]"
                    value={@form_values["security"]}
                    options={security_options()}
                    data-port={@form_values["port"]}
                    label={dgettext("dashboard_email_sending", "Connection security")}
                    errors={
                      Enum.uniq(
                        Map.get(@form_errors, :security, []) ++ Map.get(@form_errors, :port, [])
                      )
                    }
                    required
                  />
                  <.input
                    id={"smtp-username-#{@form_generation}"}
                    name="smtp[username]"
                    value=""
                    data-smtp-credential
                    label={dgettext("dashboard_email_sending", "SMTP username")}
                    errors={Map.get(@form_errors, :username, [])}
                    autocomplete="off"
                    required={!@smtp_settings || !@smtp_settings.credentials_configured}
                  />
                  <.input
                    id={"smtp-password-#{@form_generation}"}
                    name="smtp[password]"
                    type="password"
                    value=""
                    data-smtp-credential
                    label={dgettext("dashboard_email_sending", "SMTP password or app password")}
                    errors={Map.get(@form_errors, :password, [])}
                    autocomplete="new-password"
                    required={!@smtp_settings || !@smtp_settings.credentials_configured}
                  />
                  <.input
                    id="smtp-from-address"
                    name="smtp[from_address]"
                    type="email"
                    value={@form_values["from_address"]}
                    label={dgettext("dashboard_email_sending", "From address")}
                    errors={Map.get(@form_errors, :from_address, [])}
                    required
                    autocomplete="off"
                  />
                  <.input
                    id="smtp-from-name"
                    name="smtp[from_name]"
                    value={@form_values["from_name"]}
                    label={dgettext("dashboard_email_sending", "From display name")}
                    errors={Map.get(@form_errors, :from_name, [])}
                    required
                    autocomplete="off"
                  />
                </div>
                <p
                  :if={@smtp_settings && @smtp_settings.credentials_configured}
                  class="text-sm text-tymeslot-600"
                >
                  {dgettext(
                    "dashboard_email_sending",
                    "Credentials are saved securely. Leave the username and password blank to keep them, unless you change the server or port."
                  )}
                </p>
                <p class="text-sm text-tymeslot-600">
                  {dgettext(
                    "dashboard_email_sending",
                    "Use a public SMTP server with authenticated TLS. Your provider must authorise the From address and manage SPF, DKIM, and DMARC for its domain."
                  )}
                </p>
                <p class="text-sm text-tymeslot-600">
                  {dgettext(
                    "dashboard_email_sending",
                    "A test message is sent only to your current verified account email."
                  )}
                </p>
                <.info_box :if={!@verified} variant={:error} spacing={:stacked}>
                  {ErrorMessages.message(:unverified_user, :smtp)}
                </.info_box>
                <.action_button
                  id="smtp-test-save"
                  type="submit"
                  class="self-start"
                  disabled={@pending != nil || !@verified}
                >
                  <%= if @pending do %>
                    {dgettext("dashboard_email_sending", "Testing and saving…")}
                  <% else %>
                    {dgettext("dashboard_email_sending", "Test and save")}
                  <% end %>
                </.action_button>
              </fieldset>
            </.form>

            <p id="smtp-account-emails-note" class="text-sm text-tymeslot-600">
              {dgettext(
                "dashboard_email_sending",
                "Account and security emails still come from Tymeslot."
              )}
            </p>

            <div :if={@settings} class="border-t border-tymeslot-100 pt-6">
              <.action_button
                id="smtp-delete"
                variant={:danger_soft}
                disabled={@pending != nil}
                phx-click="request_delete_smtp"
                phx-target={@myself}
              >
                {delete_label(@settings)}
              </.action_button>
            </div>
          </div>
        </div>
      </.card>

      <AcknowledgementModal.acknowledgement_modal
        :if={@mode == :full and @show_custom_sender_acknowledgement_modal}
        understood={match?(%{understood: true}, @custom_sender_acknowledgement_modal_data)}
        myself={@myself}
      />

      <DeleteIdentityModal.delete_identity_modal
        :if={@mode != :hidden and @show_delete_custom_sender_modal}
        method={saved_method(@settings)}
        myself={@myself}
      />
    </div>
    """
  end

  attr :settings, Settings, required: true
  attr :instance_enabled, :boolean, required: true
  attr :error_message, :string, default: nil
  attr :myself, :any, required: true

  defp withdrawn_card(assigns) do
    ~H"""
    <.card
      title={dgettext("dashboard_email_sending", "Email sending")}
      title_id="email-sending-heading"
    >
      <div
        id="smtp-withdrawn"
        data-state={if @settings.enabled, do: "enabled", else: "disabled"}
        class="flex flex-col gap-6"
      >
        <.info_box :if={@error_message} id="smtp-error" variant={:error} spacing={:stacked}>
          {@error_message}
        </.info_box>

        <div class="space-y-2">
          <p class="text-sm text-tymeslot-600">
            {withdrawn_reason(@settings, @instance_enabled)}
          </p>
          <p class="text-sm font-medium text-tymeslot-900 break-words">
            {@settings.from_name} &lt;{@settings.from_address}&gt;
          </p>
          <p class="text-sm text-tymeslot-600">{withdrawn_identity(@settings)}</p>
        </div>

        <div class="flex flex-wrap gap-3">
          <.action_button
            :if={@settings.enabled}
            id="smtp-switch-off"
            variant={:secondary}
            phx-click="disable_smtp"
            phx-target={@myself}
          >
            {dgettext("dashboard_email_sending", "Switch off")}
          </.action_button>
          <.action_button
            id="smtp-delete"
            variant={:danger_soft}
            phx-click="request_delete_smtp"
            phx-target={@myself}
          >
            {delete_label(@settings)}
          </.action_button>
        </div>
      </div>
    </.card>
    """
  end

  # Which emails the method sends, and which stay with the platform.
  defp coverage(:smtp) do
    [
      dgettext(
        "dashboard_email_sending",
        "Your SMTP identity sends booking confirmations, reminders, cancellations, rescheduling, approvals, and guest/group notices."
      ),
      dgettext(
        "dashboard_email_sending",
        "Poll emails, dashboard calendar invitations, updates and cancellations, and booking refund notices also use your SMTP identity. Integration health, dispute and payout notices use the platform sender."
      )
    ]
  end

  defp coverage(method) do
    [
      dgettext(
        "dashboard_email_sending",
        "Your %{provider} account sends booking confirmations, reminders, cancellations, rescheduling, approvals, guest/group notices, poll emails, dashboard calendar invitations and booking refund notices. They also appear among its sent messages.",
        provider: AccountProvider.name(method)
      ),
      dgettext(
        "dashboard_email_sending",
        "Integration health, dispute and payout notices use the platform sender."
      )
    ]
  end

  defp account_label(method) do
    dgettext("dashboard_email_sending", "%{provider} account",
      provider: AccountProvider.name(method)
    )
  end

  defp smtp_setup_hint(nil) do
    dgettext(
      "dashboard_email_sending",
      "Test and save your SMTP settings to activate this sending identity."
    )
  end

  defp smtp_setup_hint(%Settings{method: method}) do
    dgettext(
      "dashboard_email_sending",
      "Saving SMTP settings replaces your connected %{provider} account.",
      provider: AccountProvider.name(method)
    )
  end

  defp delete_label(%Settings{method: :smtp}),
    do: dgettext("dashboard_email_sending", "Delete saved identity")

  defp delete_label(%Settings{method: method}) do
    dgettext("dashboard_email_sending", "Disconnect %{provider} account",
      provider: AccountProvider.name(method)
    )
  end

  defp saved_method(%Settings{method: method}), do: method
  defp saved_method(nil), do: :smtp

  defp withdrawn_reason(%Settings{method: :smtp}, true = _instance_enabled) do
    dgettext(
      "dashboard_email_sending",
      "Sending from your own email server is not available on your account, so scheduling emails use the platform sender."
    )
  end

  defp withdrawn_reason(%Settings{method: :smtp}, false = _instance_enabled) do
    dgettext(
      "dashboard_email_sending",
      "Sending from your own email server is not available on this instance, so scheduling emails use the platform sender."
    )
  end

  defp withdrawn_reason(%Settings{method: method}, true = _instance_enabled) do
    dgettext(
      "dashboard_email_sending",
      "Sending through your %{provider} account is not available on your account, so scheduling emails use the platform sender.",
      provider: AccountProvider.name(method)
    )
  end

  defp withdrawn_reason(%Settings{method: method}, false = _instance_enabled) do
    dgettext(
      "dashboard_email_sending",
      "Sending through your %{provider} account is not available on this instance, so scheduling emails use the platform sender.",
      provider: AccountProvider.name(method)
    )
  end

  defp withdrawn_identity(%Settings{method: :smtp, enabled: true}) do
    dgettext(
      "dashboard_email_sending",
      "Your saved SMTP identity is kept and comes back into use if this changes. You can switch it off, or delete it with its credentials."
    )
  end

  defp withdrawn_identity(%Settings{method: :smtp}) do
    dgettext(
      "dashboard_email_sending",
      "Your saved SMTP identity is kept, switched off. You can delete it with its credentials."
    )
  end

  defp withdrawn_identity(%Settings{enabled: true}) do
    dgettext(
      "dashboard_email_sending",
      "Your account stays connected and comes back into use if this changes. You can switch it off, or disconnect it."
    )
  end

  defp withdrawn_identity(%Settings{}) do
    dgettext(
      "dashboard_email_sending",
      "Your account stays connected, switched off. You can disconnect it."
    )
  end

  defp security_options do
    [
      {dgettext("dashboard_email_sending", "Required STARTTLS (port 587)"), "starttls"},
      {dgettext("dashboard_email_sending", "Implicit TLS (port 465)"), "implicit_tls"}
    ]
  end

  defp state(%{pending: %{key: {:switch_on, _reference}}}), do: "switching-on"
  defp state(%{pending: %{}}), do: "testing"
  defp state(%{error_message: error}) when is_binary(error), do: "attention"

  defp state(%{settings: %Settings{enabled: true} = settings, offered_accounts: offered}) do
    cond do
      # Selected, but the instance has switched the method off: its emails
      # leave from the platform until it is back.
      settings.method not in [:smtp | offered] -> "unavailable"
      is_binary(settings.last_error) -> "attention"
      true -> "enabled"
    end
  end

  defp state(%{settings: %Settings{}}), do: "disabled"
  defp state(_assigns), do: "platform"

  defp status_title("testing", _method),
    do: dgettext("dashboard_email_sending", "Testing SMTP settings")

  defp status_title("attention", _method),
    do: dgettext("dashboard_email_sending", "Email settings need attention")

  defp status_title("platform", _method), do: dgettext("dashboard_email_sending", "Email sending")

  defp status_title("enabled", :smtp),
    do: dgettext("dashboard_email_sending", "Custom SMTP is enabled")

  defp status_title("disabled", :smtp),
    do: dgettext("dashboard_email_sending", "Custom SMTP is disabled")

  defp status_title(state, method), do: account_title(state, AccountProvider.name(method))

  defp account_title("switching-on", provider) do
    dgettext("dashboard_email_sending", "Switching on your %{provider} account",
      provider: provider
    )
  end

  defp account_title("unavailable", provider) do
    dgettext("dashboard_email_sending", "Sending through %{provider} is unavailable",
      provider: provider
    )
  end

  defp account_title("enabled", provider) do
    dgettext("dashboard_email_sending", "Sending through your %{provider} account",
      provider: provider
    )
  end

  defp account_title("disabled", provider) do
    dgettext("dashboard_email_sending", "Your %{provider} account is switched off",
      provider: provider
    )
  end

  defp status_description("testing", _settings) do
    dgettext(
      "dashboard_email_sending",
      "The server is being tested. Existing email settings stay unchanged if the test fails."
    )
  end

  # Switched off, and left off by a switch-on that failed.
  defp status_description("attention", %Settings{enabled: false, method: method})
       when method != :smtp,
       do: platform_description()

  defp status_description("attention", %Settings{enabled: true, method: :smtp}) do
    dgettext(
      "dashboard_email_sending",
      "Custom SMTP remains selected. Failed scheduling emails are retried without switching to the platform sender."
    )
  end

  defp status_description(state, %Settings{method: method})
       when state in ["switching-on", "unavailable", "attention", "enabled"] and method != :smtp,
       do: account_description(state, AccountProvider.name(method))

  defp status_description("attention", _settings) do
    dgettext(
      "dashboard_email_sending",
      "Your current sending identity has not changed. Review the error and test again."
    )
  end

  defp status_description("enabled", _settings),
    do: dgettext("dashboard_email_sending", "Scheduling emails use this SMTP identity.")

  defp status_description(_state, _settings), do: platform_description()

  defp account_description("switching-on", provider) do
    dgettext(
      "dashboard_email_sending",
      "Checking that %{provider} still accepts Tymeslot's access to your account.",
      provider: provider
    )
  end

  defp account_description("unavailable", provider) do
    dgettext(
      "dashboard_email_sending",
      "This instance no longer offers sending through %{provider}. Scheduling emails use the platform sender until it does.",
      provider: provider
    )
  end

  defp account_description("attention", provider) do
    dgettext(
      "dashboard_email_sending",
      "Your %{provider} account remains selected. Failed scheduling emails are retried without switching to the platform sender.",
      provider: provider
    )
  end

  defp account_description("enabled", provider) do
    dgettext("dashboard_email_sending", "Scheduling emails use your %{provider} account.",
      provider: provider
    )
  end

  defp platform_description,
    do:
      dgettext("dashboard_email_sending", "Scheduling emails currently use the platform sender.")
end
