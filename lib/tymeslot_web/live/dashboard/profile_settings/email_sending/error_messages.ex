defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.ErrorMessages do
  @moduledoc """
  Translates fixed outcome categories, in the words of the sending method they
  came from, without exposing relay or provider responses.

  Unknown results use generic copy. Stored error codes never become user-facing
  text directly, even if a record contains an unexpected historical value.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.EmailSending.AccountProvider
  alias Tymeslot.EmailSending.SendingIdentitySchema

  @stored_codes %{
    "authentication_failed" => :authentication_failed,
    "tls_required" => :tls_required,
    "dns_failed" => :dns_failed,
    "invalid_destination" => :invalid_destination,
    "credentials_unavailable" => :credentials_unavailable,
    "invalid_settings" => :invalid_settings,
    "not_tested" => :not_tested,
    "session_timeout" => :session_timeout,
    "ambiguous_timeout" => :ambiguous_timeout,
    "delivery_failed" => :delivery_failed,
    "reconnect_required" => :reconnect_required,
    "provider_unavailable" => :provider_unavailable,
    "sending_limit_reached" => :sending_limit_reached
  }

  # About the settings page rather than a method.
  @shared_reasons [
    :stale,
    :invalid_version,
    :settings_changed,
    :not_found,
    :feature_disabled,
    :invalid_user
  ]

  @doc "Safe, actionable copy for a domain refusal or saved delivery failure."
  @spec message(term(), SendingIdentitySchema.method()) :: String.t()
  def message(reason, method \\ :smtp)

  def message(code, method) when is_binary(code),
    do: message(Map.get(@stored_codes, code, :delivery_failed), method)

  def message(reason, method) when method == :smtp or reason in @shared_reasons, do: smtp(reason)
  def message(reason, method), do: account(reason, AccountProvider.name(method))

  defp account(:reconnect_required, provider) do
    dgettext(
      "dashboard_email_sending",
      "%{provider} no longer accepts Tymeslot's access to your account. Connect it again to resume sending.",
      provider: provider
    )
  end

  defp account(:credentials_unavailable, _provider) do
    dgettext(
      "dashboard_email_sending",
      "Tymeslot cannot read its saved access to your account at the moment. Ask whoever runs this instance to restore it, or connect the account again."
    )
  end

  # Google asks for each permission with a tick box of its own.
  defp account(:permission_not_granted, "Google") do
    dgettext(
      "dashboard_email_sending",
      "Google did not grant permission to send email. Connect again and tick the box that lets Tymeslot send email on your behalf."
    )
  end

  defp account(:permission_not_granted, provider) do
    dgettext(
      "dashboard_email_sending",
      "%{provider} did not grant permission to send email. Connect again and accept the permission. Your organisation may have to approve it first.",
      provider: provider
    )
  end

  defp account(:no_mailbox, provider) do
    dgettext(
      "dashboard_email_sending",
      "This %{provider} account has no email address to send from. Choose another account.",
      provider: provider
    )
  end

  defp account(:delivery_failed, provider) do
    dgettext(
      "dashboard_email_sending",
      "%{provider} refused to send the message. Check that the account can send email, then try again.",
      provider: provider
    )
  end

  defp account(reason, provider)
       when reason in [
              :provider_unavailable,
              :connection_unavailable,
              :breaker_unavailable
            ] do
    dgettext(
      "dashboard_email_sending",
      "%{provider} is not responding at the moment. Try again shortly.",
      provider: provider
    )
  end

  # The provider refuses this deployment's OAuth app, whichever account is used.
  defp account(:oauth_client_rejected, provider) do
    dgettext(
      "dashboard_email_sending",
      "%{provider} is refusing this Tymeslot instance, not your account. Ask whoever runs this instance to put it right. You do not need to connect your account again.",
      provider: provider
    )
  end

  defp account(reason, provider)
       when reason in [:timeout, :ambiguous_timeout, :session_timeout] do
    dgettext(
      "dashboard_email_sending",
      "%{provider} did not answer in time. It may have accepted the message; check before trying again.",
      provider: provider
    )
  end

  defp account(:sending_limit_reached, provider) do
    dgettext(
      "dashboard_email_sending",
      "Your %{provider} account has reached its sending limit. It can send again once %{provider} lifts the limit, which can take several hours.",
      provider: provider
    )
  end

  defp account(:rate_limited, _provider) do
    dgettext(
      "dashboard_email_sending",
      "Too many attempts or messages at once. Wait a few minutes and try again."
    )
  end

  defp account(:unverified_user, provider) do
    dgettext(
      "dashboard_email_sending",
      "Verify your account email before connecting a %{provider} account.",
      provider: provider
    )
  end

  defp account(:not_acknowledged, _provider) do
    dgettext(
      "dashboard_email_sending",
      "Confirm how custom sending works before connecting your account."
    )
  end

  defp account(:reauthentication_required, _provider) do
    dgettext(
      "dashboard_email_sending",
      "Confirm it's you, then connect your account. Nothing was changed."
    )
  end

  defp account(:method_unavailable, provider) do
    dgettext(
      "dashboard_email_sending",
      "Sending through %{provider} is no longer available on this instance.",
      provider: provider
    )
  end

  defp account(_unknown, provider) do
    dgettext(
      "dashboard_email_sending",
      "The %{provider} account could not be connected. Your email settings were not changed. Try again.",
      provider: provider
    )
  end

  defp smtp(reason) when reason in [:stale, :invalid_version, :settings_changed, :not_found] do
    dgettext(
      "dashboard_email_sending",
      "Your email settings changed. Review the current settings and try again."
    )
  end

  defp smtp(:authentication_failed) do
    dgettext(
      "dashboard_email_sending",
      "The SMTP server refused the credentials. Check the username and password, or use an app password."
    )
  end

  defp smtp(:tls_required) do
    dgettext(
      "dashboard_email_sending",
      "The required TLS connection failed. Check the SMTP hostname and connection security."
    )
  end

  defp smtp(:dns_failed),
    do:
      dgettext(
        "dashboard_email_sending",
        "The SMTP hostname could not be resolved. Check it and try again."
      )

  defp smtp(:invalid_destination) do
    dgettext(
      "dashboard_email_sending",
      "Choose a public SMTP hostname. Private and local mail servers are not supported."
    )
  end

  defp smtp(:credentials_unavailable) do
    dgettext(
      "dashboard_email_sending",
      "The saved credentials could not be read. Enter them again and test the connection."
    )
  end

  defp smtp(:invalid_settings),
    do: dgettext("dashboard_email_sending", "Check the email settings and try again.")

  defp smtp(:reauthentication_required),
    do:
      dgettext(
        "dashboard_email_sending",
        "Confirm it's you, then save these settings again. Nothing was changed."
      )

  defp smtp(:not_tested),
    do: dgettext("dashboard_email_sending", "Test and save these settings before enabling them.")

  defp smtp(:session_timeout),
    do:
      dgettext(
        "dashboard_email_sending",
        "The SMTP server did not respond in time. Try again shortly."
      )

  defp smtp(reason) when reason in [:timeout, :ambiguous_timeout] do
    dgettext(
      "dashboard_email_sending",
      "The SMTP server timed out. It may have accepted the message; check before trying again."
    )
  end

  defp smtp(:rate_limited),
    do:
      dgettext(
        "dashboard_email_sending",
        "Too many SMTP tests or connections. Wait a few minutes and try again."
      )

  defp smtp(:unverified_user),
    do:
      dgettext(
        "dashboard_email_sending",
        "Verify your account email before testing or enabling custom SMTP."
      )

  defp smtp(:not_acknowledged),
    do:
      dgettext(
        "dashboard_email_sending",
        "Confirm how custom sending works before testing your settings."
      )

  defp smtp(reason) when reason in [:feature_disabled, :invalid_user] do
    dgettext(
      "dashboard_email_sending",
      "Email sending settings are unavailable. Reload the page to continue."
    )
  end

  defp smtp(reason) when reason in [:connection_unavailable, :breaker_unavailable] do
    dgettext(
      "dashboard_email_sending",
      "Email testing is temporarily unavailable. Try again shortly."
    )
  end

  defp smtp(_unknown),
    do:
      dgettext(
        "dashboard_email_sending",
        "The SMTP operation could not be completed. Check the settings and try again."
      )
end
