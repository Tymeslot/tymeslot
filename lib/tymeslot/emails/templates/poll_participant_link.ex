defmodule Tymeslot.Emails.Templates.PollParticipantLink do
  @moduledoc """
  Email carrying a participant's personal voting link, sent when they ask for
  it on the voting page.

  The link is the only way to vote, so receiving it proves the address. Anyone
  can type any address into that form, so the email names no one but the host:
  not even the name the requester typed, which would otherwise put a stranger's
  words into someone else's inbox. It says plainly that ignoring it is safe.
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

  alias Tymeslot.Locales
  alias Tymeslot.Polls.{PollParticipantSchema, PollSchema}
  alias Tymeslot.Utils.DateTimeUtils

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  @intent :confirmed

  @spec render(PollSchema.t(), PollParticipantSchema.t(), String.t()) :: Swoosh.Email.t()
  def render(%PollSchema{} = poll, %PollParticipantSchema{} = participant, voting_url)
      when is_binary(voting_url) do
    report_url = ReportLine.for_host(poll.user_id, poll: poll.token)
    locale = Locales.acceptable(participant.locale, :booking) || Locales.booking_default_locale()
    host_name = PollHost.display_name(poll)
    deadline = formatted_deadline(poll, participant, locale)

    RecipientLocale.with_guest(locale, PollHost.address_form(poll), fn ->
      place = PollPlace.line(poll)

      html_body =
        TemplateHelper.compile_system_template(
          mjml_content(poll, participant, host_name, {deadline, place}, voting_url),
          dgettext("emails_polls", "Your link to vote on %{title}", title: poll.title),
          dgettext("emails_polls", "%{host} is looking for a time for %{title}.",
            host: host_name,
            title: poll.title
          ),
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_polls", "Poll"),
          stage_title: dgettext("emails_polls", "Your voting link"),
          stage_subtitle:
            dgettext("emails_polls", "%{host} is looking for a time for %{title}.",
              host: host_name,
              title: poll.title
            )
        )

      MjmlEmail.base_email(sender: poll.email_sender)
      |> to(participant.email)
      |> MjmlEmail.from_organizer(host_name, poll.email_sender)
      |> MjmlEmail.put_reply_to(host_name, PollHost.email(poll))
      |> subject(dgettext("emails_polls", "Your link to vote on \"%{title}\"", title: poll.title))
      |> html_body(html_body)
      |> text_body(build_text_body(poll, participant, host_name, {deadline, place}, voting_url))
      |> ReportLine.put_text(report_url)
    end)
  end

  defp mjml_content(poll, participant, host_name, {deadline, place}, voting_url) do
    """
    #{Text.centered_text(intro(poll, participant, host_name), padding: "4px 0 12px 0")}

    #{PollPlace.mjml(place)}

    #{deadline_block(deadline)}

    #{Buttons.action_button(@intent, dgettext("emails_polls", "Vote Now"), voting_url, full_width: true, size: :large)}

    #{Text.troubleshooting_link(voting_url)}

    #{Text.system_footer_note(personal_note())}

    #{Text.system_footer_note(ignore_note(participant))}
    """
  end

  # Someone who already saved responses is asking for their link again: what
  # they saved counts already. An invitee is confirmed from the start but has
  # not voted, so for them the first-time wording is the true one.
  defp intro(poll, %PollParticipantSchema{voted_at: %DateTime{}}, host_name) do
    dgettext(
      "emails_polls",
      "Here is your link to vote on %{title} for %{host} again. The responses you saved already count, and you can change them through it at any time.",
      title: poll.title,
      host: host_name
    )
  end

  defp intro(poll, _participant, host_name) do
    dgettext(
      "emails_polls",
      "Here is your link to vote on %{title} for %{host}. Your responses count once you save them through it.",
      title: poll.title,
      host: host_name
    )
  end

  defp personal_note do
    dgettext(
      "emails_polls",
      "This link is yours alone: anyone who has it can change your responses, so please don't share it. Keep this email to come back later."
    )
  end

  defp ignore_note(%PollParticipantSchema{voted_at: %DateTime{}}) do
    dgettext(
      "emails_polls",
      "Didn't ask for this? Then you can ignore this email. Your saved responses stay as they are."
    )
  end

  defp ignore_note(_participant) do
    dgettext(
      "emails_polls",
      "Didn't ask for this? Then you can ignore this email. Nothing is recorded unless the link is used."
    )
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

  defp build_text_body(poll, participant, host_name, {deadline, place}, voting_url) do
    """
    #{dgettext("emails_polls", "Your link to vote on \"%{title}\"", title: poll.title)}

    #{intro(poll, participant, host_name)}
    #{PollPlace.text(place)}#{deadline_text(deadline)}
    #{dgettext("emails_polls", "Vote here:")}
    #{voting_url}

    #{personal_note()}

    #{ignore_note(participant)}
    """
  end

  defp deadline_text(nil), do: ""

  defp deadline_text(deadline) do
    "\n#{dgettext("emails_polls", "Voting closes:")} #{deadline}\n"
  end

  defp formatted_deadline(%PollSchema{deadline_at: nil}, _participant, _locale), do: nil

  defp formatted_deadline(%PollSchema{deadline_at: deadline_at} = poll, participant, locale) do
    deadline_at
    |> DateTimeUtils.convert_to_timezone(participant.timezone || poll.timezone || "UTC")
    |> Formatting.format_datetime(locale)
  end
end
