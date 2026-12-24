defmodule Tymeslot.Emails.Templates.CustomSenderFailing do
  @moduledoc """
  Tells an organiser that their own email server or connected account stopped
  sending their booking emails. A failing custom sender has no fallback to the
  platform sender, so until the owner acts their guests receive nothing.

  The reason is one of `Tymeslot.EmailSending.DeliveryStatus`'s fixed codes,
  rendered as a short phrase. Host names, usernames and relay replies never
  reach this email. It is built with the platform sender (`base_email/0`), as
  it must never be routed through the identity it reports as broken.

  Rendered in the recipient's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Account mail to the organiser, never to a booking guest.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.RecipientLocale

  alias Tymeslot.Emails.Shared.{
    Buttons,
    Callouts,
    Greeting,
    MjmlEmail,
    TemplateHelper,
    Text,
    Urls
  }

  alias Tymeslot.EmailSending.DeliveryStatus

  @intent :cancelled

  # One phrase per fixed status code, completing "through your email provider (...)".
  @reasons %{
    "authentication_failed" =>
      dgettext_noop("emails_account", "the server refused the username or password"),
    "tls_required" =>
      dgettext_noop("emails_account", "a secure connection to the server could not be made"),
    "dns_failed" => dgettext_noop("emails_account", "the server's address could not be found"),
    "invalid_destination" =>
      dgettext_noop("emails_account", "the server's address is not a public mail server"),
    "credentials_unavailable" =>
      dgettext_noop("emails_account", "the saved sign-in details could not be read"),
    "invalid_settings" => dgettext_noop("emails_account", "the saved settings are not valid"),
    "not_tested" => dgettext_noop("emails_account", "the saved settings have not been tested"),
    "session_timeout" => dgettext_noop("emails_account", "the server did not respond in time"),
    "ambiguous_timeout" =>
      dgettext_noop("emails_account", "the server stopped responding while sending"),
    "delivery_failed" => dgettext_noop("emails_account", "the server refused the message"),
    "reconnect_required" =>
      dgettext_noop("emails_account", "your provider no longer accepts Tymeslot's access"),
    "provider_unavailable" =>
      dgettext_noop("emails_account", "your provider is not accepting messages at the moment"),
    "sending_limit_reached" =>
      dgettext_noop("emails_account", "your account has reached its provider's sending limit")
  }

  @doc """
  The email, addressed and rendered in the recipient's locale. `category` is
  a stored status code; an unknown one is described generically.
  """
  @spec render(Tymeslot.Emails.EmailService.user_map(), String.t()) :: Email.t()
  def render(user, category) do
    RecipientLocale.with_user_locale(user, fn ->
      copy = copy(category)

      MjmlEmail.base_email()
      |> Email.to({user.name || user.email, user.email})
      |> Email.subject(copy.subject)
      |> Email.html_body(html_body(user, copy))
      |> Email.text_body(text_body(user, copy))
    end)
  end

  defp copy(category) do
    %{
      subject: dgettext("emails_account", "Your booking emails are not being sent"),
      body:
        dgettext(
          "emails_account",
          "Tymeslot could not send your booking emails through your email provider (%{reason}).",
          reason: reason(category)
        ),
      impact:
        dgettext(
          "emails_account",
          "Until this is fixed, your guests will not receive confirmations, reminders or cancellations."
        ),
      fix: fix(category),
      button: dgettext("emails_account", "Open email sending settings")
    }
  end

  defp fix("reconnect_required") do
    dgettext(
      "emails_account",
      "Open Profile > Email sending and connect your account again, or switch custom sending off to use Tymeslot's sender."
    )
  end

  defp fix(_category) do
    dgettext(
      "emails_account",
      "Open Profile > Email sending to fix it, or switch custom sending off to use Tymeslot's sender."
    )
  end

  defp reason(category) do
    msgid = Map.fetch!(@reasons, DeliveryStatus.sanitize(category) || "delivery_failed")
    Gettext.dgettext(TymeslotWeb.Gettext, "emails_account", msgid)
  end

  defp html_body(user, copy) do
    mjml_content = """
    #{Text.centered_html(Greeting.html(user), padding: "8px 0 4px 0", font_size: "16px")}

    #{Text.centered_text(copy.body, padding: "0 0 16px 0")}

    #{Callouts.alert_box(@intent, copy.impact)}

    #{Text.centered_text(copy.fix, padding: "16px 0 8px 0")}

    #{Buttons.action_button(@intent, copy.button, Urls.email_sending_settings_url(), full_width: true, size: :large)}
    """

    TemplateHelper.compile_system_template(
      mjml_content,
      copy.subject,
      copy.impact,
      intent: @intent,
      eyebrow: dgettext("emails_account", "Email sending"),
      stage_title: copy.subject
    )
  end

  defp text_body(user, copy) do
    """
    #{copy.subject}

    #{Greeting.text(user)}

    #{copy.body}

    #{copy.impact}

    #{copy.fix}

    #{copy.button}: #{Urls.email_sending_settings_url()}
    """
  end
end
