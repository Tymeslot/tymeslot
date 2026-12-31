defmodule Tymeslot.Emails.Templates.PollDeadlineReminder do
  @moduledoc """
  Email nudging a poll participant to cast their vote before the deadline.

  Sent to a single participant in their own locale, from the poll's host. The
  body carries the poll title, the host's name, the deadline rendered in the
  participant's timezone, and a call-to-action linking to the voting page.
  """

  import Swoosh.Email

  alias Tymeslot.Emails.RecipientLocale

  alias Tymeslot.Emails.Shared.{
    Buttons,
    Formatting,
    MjmlEmail,
    PollHost,
    PollPlace,
    ReportLine,
    Sanitise,
    Styles,
    TemplateHelper,
    Text
  }

  alias Tymeslot.Utils.DateTimeUtils

  alias Tymeslot.Locales
  alias Tymeslot.Polls.{PollParticipantSchema, PollSchema}

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  # A deadline reminder is a time-sensitive prompt to act.
  @intent :alert

  @spec render(PollSchema.t(), PollParticipantSchema.t(), String.t()) :: Swoosh.Email.t()
  def render(%PollSchema{} = poll, %PollParticipantSchema{} = participant, voting_url)
      when is_binary(voting_url) do
    report_url = ReportLine.for_host(poll.user_id, poll: poll.token)
    locale = Locales.acceptable(participant.locale, :booking) || Locales.booking_default_locale()
    host_name = PollHost.display_name(poll)
    deadline = formatted_deadline(poll, participant, locale)

    RecipientLocale.with_guest(locale, PollHost.address_form(poll), fn ->
      place = PollPlace.line(poll)
      mjml_content = mjml_content(poll, host_name, {deadline, place}, voting_url)

      html_body =
        TemplateHelper.compile_system_template(
          mjml_content,
          dgettext("emails_polls", "Vote on %{title}", title: poll.title),
          dgettext("emails_polls", "%{host} is waiting for your vote on %{title}.",
            host: host_name,
            title: poll.title
          ),
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_polls", "Reminder"),
          stage_title: dgettext("emails_polls", "Your vote is needed"),
          stage_subtitle:
            dgettext("emails_polls", "Help %{host} lock in a time for %{title}.",
              host: host_name,
              title: poll.title
            )
        )

      MjmlEmail.base_email(sender: poll.email_sender)
      |> to(PollParticipantSchema.email_recipient(participant))
      |> MjmlEmail.from_organizer(host_name, poll.email_sender)
      |> MjmlEmail.put_reply_to(host_name, PollHost.email(poll))
      |> subject(dgettext("emails_polls", "Reminder: vote on \"%{title}\"", title: poll.title))
      |> html_body(html_body)
      |> text_body(build_text_body(poll, host_name, {deadline, place}, voting_url))
      |> ReportLine.put_text(report_url)
    end)
  end

  defp mjml_content(poll, host_name, {deadline, place}, voting_url) do
    """
    #{Text.centered_text(dgettext("emails_polls", "%{host} invited you to help pick a time for %{title}. Your vote is still outstanding.", host: host_name, title: poll.title), padding: "4px 0 12px 0")}

    #{PollPlace.mjml(place)}

    #{deadline_block(deadline)}

    #{Buttons.action_button(@intent, dgettext("emails_polls", "Cast Your Vote"), voting_url, full_width: true, size: :large)}

    #{Text.troubleshooting_link(voting_url)}
    """
  end

  defp deadline_block(nil), do: ""

  defp deadline_block(deadline) do
    """
    #{Text.section_title(dgettext("emails_polls", "Voting closes"))}
    <mj-text font-size="16px" color="#{Styles.ink_soft()}" line-height="24px" align="center" padding="0 0 8px 0">
      #{Sanitise.sanitize_for_email(deadline)}
    </mj-text>
    """
  end

  defp build_text_body(poll, host_name, {deadline, place}, voting_url) do
    """
    #{dgettext("emails_polls", "Reminder: vote on \"%{title}\"", title: poll.title)}

    #{dgettext("emails_polls", "%{host} invited you to help pick a time for %{title}. Your vote is still outstanding.", host: host_name, title: poll.title)}
    #{PollPlace.text(place)}#{deadline_text(deadline)}
    #{dgettext("emails_polls", "Cast your vote:")}
    #{voting_url}
    """
  end

  defp deadline_text(nil), do: ""

  defp deadline_text(deadline) do
    "\n#{dgettext("emails_polls", "Voting closes:")} #{deadline}\n"
  end

  defp formatted_deadline(%PollSchema{deadline_at: nil}, _participant, _locale), do: nil

  defp formatted_deadline(
         %PollSchema{deadline_at: deadline_at, timezone: poll_timezone},
         participant,
         locale
       ) do
    timezone = participant.timezone || poll_timezone || "UTC"

    deadline_at
    |> DateTimeUtils.convert_to_timezone(timezone)
    |> Formatting.format_datetime(locale)
  end
end
