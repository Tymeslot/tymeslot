defmodule Tymeslot.Emails.Templates.CustomSenderChanged do
  @moduledoc """
  Tells an organiser that the custom sender for their booking emails was
  changed. Switching the sender off or deleting it asks for no recent sign-in,
  and one is no proof that it was the owner who saved, connected or switched on
  a sender. This email is how they learn of a change made from a session that
  was not theirs.

  It names only what kind of change was made and when, in the owner's own
  timezone: never a host, username, password or From address. It is built with
  the platform sender (`base_email/0`), never through the identity it is about.

  Each change the owner can make is one whole sentence, so that it translates
  as one, followed by "if this was you". A new kind of such change is one more
  row in `@sentences`. `"purged"`, `"purged_google"` and `"purged_microsoft"`
  are the exception: the instance's operator removed the stored credentials, or
  the stored access to a connected account, so the owner did not make it and is
  asked to act instead (`EmailSending.purge_all_credentials/1`).

  Rendered in the recipient's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Account mail to the organiser, never to a booking guest.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.HostClock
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

  alias Tymeslot.Utils.LocaleFormat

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

  @owner_changes Map.keys(@sentences)
  @operator_changes ["purged", "purged_google", "purged_microsoft"]
  @changes @operator_changes ++ @owner_changes

  @doc "Every change this email can describe, as stored in its job's args."
  @spec changes() :: [String.t()]
  def changes, do: @changes

  @doc "The changes an owner makes to their own sender."
  @spec owner_changes() :: [String.t()]
  def owner_changes, do: @owner_changes

  @doc "The changes the instance's operator makes to every sender at once."
  @spec operator_changes() :: [String.t()]
  def operator_changes, do: @operator_changes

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

  # Every copy has the same shape: a subject, the lead paragraphs, a callout
  # and its title, and the settings button. The first lead follows the
  # greeting's comma, so German starts it in lower case.
  defp copy(_user, "purged", _changed_at) do
    %{
      subject: dgettext("emails_account", "The credentials for your custom sender were removed"),
      lead: [
        dgettext(
          "emails_account",
          "As a security precaution, the operator of this Tymeslot instance removed the stored credentials for your custom sender."
        ),
        dgettext(
          "emails_account",
          "Your booking emails are being sent by Tymeslot's sender for now."
        )
      ],
      callout_title: dgettext("emails_account", "What to do"),
      callout:
        dgettext(
          "emails_account",
          "To be safe, change the email password or app password you used, then set up custom sending again."
        ),
      button: dgettext("emails_account", "Open email sending settings")
    }
  end

  defp copy(_user, "purged_google", _changed_at) do
    purged_account(
      "Google",
      dgettext(
        "emails_account",
        "Tymeslot also asked Google to withdraw that access. This ends every connection between Tymeslot and the same Google account, so if you use it for calendars or Google Meet, reconnect those too, then connect it again for sending. To be safe, check in your Google account that Tymeslot no longer has access before you reconnect."
      )
    )
  end

  defp copy(_user, "purged_microsoft", _changed_at) do
    purged_account(
      "Microsoft",
      dgettext(
        "emails_account",
        "To be safe, remove Tymeslot from the apps that can access your Microsoft account, then connect it again. If you use the same account for calendars or Teams meetings in Tymeslot, reconnect those too."
      )
    )
  end

  defp copy(user, change, changed_at) do
    date =
      HostClock.format_datetime(changed_at, user.id, Gettext.get_locale(TymeslotWeb.Gettext))

    %{
      subject: dgettext("emails_account", "Your email sending settings were changed"),
      lead: [
        Gettext.dgettext(TymeslotWeb.Gettext, "emails_account", Map.fetch!(@sentences, change),
          date: date
        ),
        dgettext("emails_account", "If this was you, there's nothing to do.")
      ],
      callout_title: dgettext("emails_account", "Wasn't you?"),
      callout:
        dgettext(
          "emails_account",
          "If it wasn't, delete the custom sender under Profile > Email sending, change your Tymeslot password, and revoke the email password or app access you used."
        ),
      button: dgettext("emails_account", "Open email sending settings")
    }
  end

  defp purged_account(provider, callout) do
    %{
      subject:
        dgettext("emails_account", "Your %{provider} account was disconnected from sending",
          provider: provider
        ),
      lead: [
        dgettext(
          "emails_account",
          "As a security precaution, the operator of this Tymeslot instance removed its stored access to the %{provider} account that sends your booking emails.",
          provider: provider
        ),
        dgettext(
          "emails_account",
          "Your booking emails are being sent by Tymeslot's sender for now."
        )
      ],
      callout_title: dgettext("emails_account", "What to do"),
      callout: callout,
      button: dgettext("emails_account", "Open email sending settings")
    }
  end

  defp html_body(user, copy) do
    last = length(copy.lead) - 1

    lead_html =
      copy.lead
      |> Enum.with_index()
      |> Enum.map_join("\n\n", fn {text, index} ->
        Text.centered_text(text, padding: if(index == last, do: "0 0 20px 0", else: "0 0 8px 0"))
      end)

    mjml_content = """
    #{Text.centered_html(Greeting.html(user), padding: "8px 0 4px 0", font_size: "16px")}

    #{lead_html}

    #{Callouts.alert_box(:cancelled, copy.callout, title: copy.callout_title)}

    #{Buttons.action_button(@intent, copy.button, Urls.email_sending_settings_url(), full_width: true, size: :large)}
    """

    TemplateHelper.compile_system_template(
      mjml_content,
      copy.subject,
      LocaleFormat.capitalize_first(hd(copy.lead)),
      intent: @intent,
      eyebrow: dgettext("emails_account", "Security"),
      stage_title: copy.subject
    )
  end

  defp text_body(user, copy) do
    """
    #{copy.subject}

    #{Greeting.text(user)}

    #{Enum.join(copy.lead, " ")}

    #{copy.callout}

    #{copy.button}: #{Urls.email_sending_settings_url()}
    """
  end
end
