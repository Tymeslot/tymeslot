defmodule Tymeslot.Emails.Templates.ChannelSwitchedOff do
  @moduledoc """
  Tells an owner that Tymeslot has stopped sending their booking events to a
  webhook, Slack or Telegram connection, names the connection and says why.
  Tymeslot never switches one back on by itself, so the email says how.

  Rendered in the recipient's locale.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  alias Swoosh.Email
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.{IntegrationNotice, Urls}

  @type channel :: :webhook | :slack | :telegram

  @doc """
  The email, addressed and rendered in the recipient's locale. `name` is the
  owner's own name for the connection. `reason` is what its `disabled_reason`
  decodes to; one without a sentence of its own is described generically.
  """
  @spec render(Tymeslot.Emails.EmailService.user_map(), channel(), String.t(), atom()) ::
          Email.t()
  def render(user, channel, name, reason) do
    RecipientLocale.with_user_locale(user, fn ->
      IntegrationNotice.email(user, copy(channel, name, reason))
    end)
  end

  defp copy(channel, name, reason) do
    title = title(channel)

    stopped =
      dgettext(
        "emails_integrations",
        "Tymeslot no longer sends your booking events to \"%{name}\".",
        name: name
      )

    %{
      subject: title,
      title: title,
      preheader: stopped,
      subtitle: stopped,
      eyebrow: dgettext("emails_integrations", "Automation"),
      reason: reason(channel, reason, name),
      happening_heading: dgettext("emails_integrations", "What's happening?"),
      happening:
        dgettext(
          "emails_integrations",
          "New bookings, changes and cancellations are not sent to \"%{name}\" until you switch it back on, and those you miss are not sent later. Your bookings, calendars and emails are not affected.",
          name: name
        ),
      next_heading: dgettext("emails_integrations", "How do I bring it back?"),
      next: [
        dgettext("emails_integrations", "Open Automation in your dashboard"),
        dgettext(
          "emails_integrations",
          "Fix the cause and switch the connection back on, or delete it and set it up again"
        ),
        dgettext("emails_integrations", "If you no longer need it, you can simply delete it")
      ],
      button: dgettext("emails_integrations", "Open Automation"),
      settings_url: Urls.automation_url(),
      footer:
        dgettext(
          "emails_integrations",
          "Tymeslot does not switch the connection back on by itself. This is the only email about it, unless it is switched off again later."
        )
    }
  end

  defp title(:slack),
    do: dgettext("emails_integrations", "Your Slack connection has been switched off")

  defp title(:telegram),
    do: dgettext("emails_integrations", "Your Telegram connection has been switched off")

  defp title(:webhook),
    do: dgettext("emails_integrations", "Your webhook has been switched off")

  defp reason(_channel, :failure_limit, name),
    do:
      dgettext(
        "emails_integrations",
        "Every message to \"%{name}\" has failed for at least a day.",
        name: name
      )

  defp reason(:slack, :token_revoked, name),
    do:
      dgettext(
        "emails_integrations",
        "Slack no longer accepts Tymeslot's access for \"%{name}\".",
        name: name
      )

  defp reason(:slack, :account_inactive, name),
    do:
      dgettext(
        "emails_integrations",
        "The Slack account or workspace behind \"%{name}\" is no longer active.",
        name: name
      )

  defp reason(:slack, :channel_not_found, name),
    do:
      dgettext(
        "emails_integrations",
        "Slack can no longer find the channel \"%{name}\" posts to.",
        name: name
      )

  defp reason(:slack, :webhook_url_revoked, name),
    do:
      dgettext(
        "emails_integrations",
        "The webhook URL that \"%{name}\" posts to has been removed in Slack.",
        name: name
      )

  defp reason(:telegram, :token_revoked, name),
    do:
      dgettext(
        "emails_integrations",
        "Telegram no longer accepts the bot token of \"%{name}\".",
        name: name
      )

  defp reason(:telegram, :bot_blocked, name),
    do:
      dgettext(
        "emails_integrations",
        "The bot that posts for \"%{name}\" has been blocked in Telegram.",
        name: name
      )

  defp reason(:telegram, :channel_not_found, name),
    do:
      dgettext(
        "emails_integrations",
        "The bot can no longer reach the Telegram chat of \"%{name}\": it was removed from the chat, or the chat is gone.",
        name: name
      )

  defp reason(_channel, _reason, name),
    do:
      dgettext(
        "emails_integrations",
        "\"%{name}\" no longer accepts messages from Tymeslot.",
        name: name
      )
end
