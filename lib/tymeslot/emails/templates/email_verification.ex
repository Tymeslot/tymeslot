defmodule Tymeslot.Emails.Templates.EmailVerification do
  @moduledoc """
  Email template for user email verification.
  """
  use Gettext, backend: TymeslotWeb.Gettext
  # Account mail to a user of the app, never to a booking guest.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.RecipientLocale

  alias Tymeslot.Emails.Shared.{Buttons, Greeting, MjmlEmail, TemplateHelper, Text}

  # A first-contact email welcoming a new user in.
  @intent :confirmed

  @doc """
  The email, addressed and rendered in the recipient's locale.
  """
  @spec render(
          Tymeslot.Emails.EmailService.user_map(),
          String.t()
        ) :: Email.t()
  def render(user, verification_url) do
    RecipientLocale.with_user_locale(user, fn ->
      MjmlEmail.base_email()
      |> Email.to({user.name || user.email, user.email})
      |> Email.subject(dgettext("emails_account", "Verify your email address"))
      |> Email.html_body(html_body(user, verification_url))
      |> Email.text_body(text_body(user, verification_url))
    end)
  end

  defp html_body(user, verification_url) do
    mjml_content = """
    #{Text.centered_html(Greeting.html(user), padding: "8px 0 4px 0", font_size: "16px")}

    #{Text.centered_text(dgettext("emails_account", "We're glad you're here. One quick step and your calendar will be ready to go - please confirm your email below."), padding: "0 0 20px 0")}

    #{Buttons.action_button(@intent, dgettext("emails_account", "Confirm Email & Get Started"), verification_url, full_width: true, size: :large)}

    #{Text.system_footer_note(dgettext("emails_account", "For your security, this link expires in 24 hours. If you didn't sign up for Tymeslot, you can ignore this email."))}

    #{Text.divider(margin: "28px 0 16px 0")}

    #{Text.troubleshooting_link(verification_url)}
    """

    TemplateHelper.compile_system_template(
      mjml_content,
      dgettext("emails_account", "Account Verification"),
      dgettext("emails_account", "Welcome to Tymeslot - please verify your email."),
      intent: @intent,
      eyebrow: dgettext("emails_account", "Welcome"),
      stage_title: dgettext("emails_account", "Welcome to Tymeslot"),
      stage_subtitle: dgettext("emails_account", "Let's get you scheduling in under a minute.")
    )
  end

  defp text_body(user, verification_url) do
    """
    #{dgettext("emails_account", "Welcome to Tymeslot!")}

    #{Greeting.text(user)}

    #{dgettext("emails_account", "We're excited to have you on board! To start scheduling meetings and simplify your calendar, please verify your email address.")}

    #{dgettext("emails_account", "Confirm Email & Get Started:")}
    #{verification_url}

    #{dgettext("emails_account", "For your security, this link expires in 24 hours. If you didn't sign up for Tymeslot, no further action is needed.")}
    """
  end
end
