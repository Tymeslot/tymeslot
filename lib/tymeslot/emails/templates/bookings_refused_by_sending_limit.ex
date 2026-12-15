defmodule Tymeslot.Emails.Templates.BookingsRefusedBySendingLimit do
  @moduledoc """
  Tells an organiser that a booking on their pages was refused because the
  guests its visitor brought would have passed their sending limit for
  invitations (`Tymeslot.AccountLimits.SendingBudget.RefusedBookings`). The
  visitor was told and asked to book without their guests; the organiser
  would otherwise never know.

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

  @intent :alert

  @doc "The email, addressed and rendered in the recipient's locale."
  @spec render(Tymeslot.Emails.EmailService.user_map()) :: Email.t()
  def render(user) do
    RecipientLocale.with_user_locale(user, fn ->
      copy = copy()

      MjmlEmail.base_email()
      |> Email.to({user.name || user.email, user.email})
      |> Email.subject(copy.subject)
      |> Email.html_body(html_body(user, copy))
      |> Email.text_body(text_body(user, copy))
    end)
  end

  defp copy do
    %{
      subject: dgettext("emails_account", "A booking on your page was refused"),
      body:
        dgettext(
          "emails_account",
          "Someone booking on your page wanted to bring guests, but inviting them would have passed your sending limit for invitations, so the booking was refused. They were asked to book again without their guests."
        ),
      impact:
        dgettext(
          "emails_account",
          "Until your limit has room again, bookings that bring guests are refused. Bookings without guests are not affected."
        ),
      when_room:
        dgettext(
          "emails_account",
          "The limit counts the invitations sent over the last hour and the last day, so room comes back as they age. Your dashboard shows when."
        ),
      button: dgettext("emails_account", "Open your dashboard")
    }
  end

  defp html_body(user, copy) do
    mjml_content = """
    #{Text.centered_html(Greeting.html(user), padding: "8px 0 4px 0", font_size: "16px")}

    #{Text.centered_text(copy.body, padding: "0 0 16px 0")}

    #{Callouts.alert_box(@intent, copy.impact)}

    #{Text.centered_text(copy.when_room, padding: "16px 0 8px 0")}

    #{Buttons.action_button(@intent, copy.button, Urls.dashboard_url(), full_width: true, size: :large)}
    """

    TemplateHelper.compile_system_template(
      mjml_content,
      copy.subject,
      copy.impact,
      intent: @intent,
      eyebrow: dgettext("emails_account", "Sending limit"),
      stage_title: copy.subject
    )
  end

  defp text_body(user, copy) do
    """
    #{copy.subject}

    #{Greeting.text(user)}

    #{copy.body}

    #{copy.impact}

    #{copy.when_room}

    #{copy.button}: #{Urls.dashboard_url()}
    """
  end
end
