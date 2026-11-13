defmodule Tymeslot.Emails.Templates.CustomSenderChanged do
  @moduledoc """
  Tells an organiser that the custom sender for their booking emails was
  changed. Saving sending settings asks for no re-authentication, so this
  email is how an owner learns about a change made from a session that was
  not theirs.

  It names only what kind of change was made and when, in the owner's own
  timezone: never a host, username, password or From address. It is built with
  the platform sender (`base_email/0`), never through the identity it is about.

  Each change is one whole sentence, so that it translates as one. A new kind
  of change is one more row in `@sentences`.

  Rendered in the recipient's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Swoosh.Email
  alias Tymeslot.Emails.HostClock
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.{Buttons, Callouts, Greeting, MjmlEmail, TemplateHelper, Text}
  alias Tymeslot.Utils.UrlBuilder

  @intent :alert

  @sentences %{
    "added" =>
      dgettext_noop(
        "emails_account",
        "The custom sender for your booking emails was added on %{date}."
      ),
    "updated" =>
      dgettext_noop(
        "emails_account",
        "The custom sender for your booking emails was updated on %{date}."
      ),
    "enabled" =>
      dgettext_noop(
        "emails_account",
        "The custom sender for your booking emails was enabled on %{date}."
      ),
    "disabled" =>
      dgettext_noop(
        "emails_account",
        "The custom sender for your booking emails was disabled on %{date}."
      ),
    "deleted" =>
      dgettext_noop(
        "emails_account",
        "The custom sender for your booking emails was deleted on %{date}."
      )
  }

  @changes Map.keys(@sentences)

  @doc "Every change this email can describe, as stored in its job's args."
  @spec changes() :: [String.t()]
  def changes, do: @changes

  @doc """
  The email, addressed and rendered in the recipient's locale, saying that
  `change` (one of `changes/0`) was made at `changed_at`.
  """
  @spec render(Tymeslot.Emails.EmailService.user_map(), String.t(), DateTime.t()) :: Email.t()
  def render(user, change, %DateTime{} = changed_at) when change in @changes do
    RecipientLocale.with_user_locale(user, fn ->
      copy = copy(user, change, changed_at)

      MjmlEmail.base_email()
      |> Email.to({user.name || user.email, user.email})
      |> Email.subject(copy.subject)
      |> Email.html_body(html_body(user, copy))
      |> Email.text_body(text_body(user, copy))
    end)
  end

  defp copy(user, change, changed_at) do
    date =
      HostClock.format_datetime(changed_at, user.id, Gettext.get_locale(TymeslotWeb.Gettext))

    %{
      subject: dgettext("emails_account", "Your email sending settings were changed"),
      changed:
        Gettext.dgettext(TymeslotWeb.Gettext, "emails_account", Map.fetch!(@sentences, change),
          date: date
        ),
      if_you: dgettext("emails_account", "If this was you, there's nothing to do."),
      if_not:
        dgettext(
          "emails_account",
          "If it wasn't, delete the custom sender under Profile > Email sending, change your Tymeslot password, and revoke the email password or app access you used."
        ),
      button: dgettext("emails_account", "Open email sending settings")
    }
  end

  defp html_body(user, copy) do
    mjml_content = """
    #{Text.centered_html(Greeting.html(user), padding: "8px 0 4px 0", font_size: "16px")}

    #{Text.centered_text(copy.changed, padding: "0 0 8px 0")}

    #{Text.centered_text(copy.if_you, padding: "0 0 20px 0")}

    #{Callouts.alert_box(:cancelled, copy.if_not, title: dgettext("emails_account", "Wasn't you?"))}

    #{Buttons.action_button(@intent, copy.button, settings_url(), full_width: true, size: :large)}
    """

    TemplateHelper.compile_system_template(
      mjml_content,
      copy.subject,
      copy.changed,
      intent: @intent,
      eyebrow: dgettext("emails_account", "Security"),
      stage_title: copy.subject
    )
  end

  defp text_body(user, copy) do
    """
    #{copy.subject}

    #{Greeting.text(user)}

    #{copy.changed} #{copy.if_you}

    #{copy.if_not}

    #{copy.button}: #{settings_url()}
    """
  end

  # Profile > Email sending, where the custom sender is fixed or removed.
  defp settings_url, do: UrlBuilder.build_url("/dashboard/settings#email-sending-settings")
end
