defmodule Tymeslot.Emails.Templates.VideoLinkReady do
  @moduledoc """
  Email template for the join link of a meeting whose people were told about
  it before its video room existed, or, with `replaces_video_link: true` in
  the details, whose earlier link no longer works. Role-dispatched via
  `render/3`.

  Sent by `Tymeslot.Notifications.Email.VideoLinkEmails` to the booker or
  each group participant (`:attendee`, the meeting as that person sees it)
  and to each guest (`:guest`), each with the link that is theirs
  (`JoinUrl.for/2`). The attached calendar entry is the meeting's next
  revision, so it adds the link to the entry already in their calendar.
  """

  import Swoosh.Email

  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Meetings.CalendarText.IcsGenerator

  alias Tymeslot.Emails.Shared.{
    Formatting,
    JoinUrl,
    MeetingComponents,
    MjmlEmail,
    ReportLine,
    TemplateHelper,
    Text,
    TextBodyHelper
  }

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  @intent :confirmed

  @spec render(:attendee | :guest, String.t(), Tymeslot.Emails.EmailService.appointment_details()) ::
          Swoosh.Email.t()
  def render(:attendee, attendee_email, appointment_details) do
    locale = RecipientLocale.attendee_locale(appointment_details)

    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(appointment_details), fn ->
      email(
        {appointment_details.attendee_name, attendee_email},
        :attendee,
        appointment_details,
        locale,
        {attendee_intro(appointment_details), JoinUrl.for(:attendee, appointment_details)}
      )
    end)
  end

  def render(:guest, guest_email, appointment_details) do
    # Guests inherit the booker's locale, as their invitation does.
    locale = RecipientLocale.attendee_locale(appointment_details)

    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(appointment_details), fn ->
      guest_name = Map.get(appointment_details, :guest_name) || guest_email
      guest_video_url = JoinUrl.for(:guest, appointment_details)

      email(
        {guest_name, guest_email},
        :guest,
        # The calendar entry advertises the guests' link, as the email does.
        Map.put(appointment_details, :meeting_url, guest_video_url),
        locale,
        {guest_intro(guest_name, appointment_details), guest_video_url}
      )
    end)
  end

  defp attendee_intro(%{replaces_video_link: true} = details) do
    dgettext(
      "emails_booking",
      "Hi %{name} - the video link you had for our meeting no longer works. Please use this one instead.",
      name: details.attendee_name
    )
  end

  defp attendee_intro(details) do
    dgettext(
      "emails_booking",
      "Hi %{name} - the video link for our meeting wasn't ready earlier, so here it is.",
      name: details.attendee_name
    )
  end

  defp guest_intro(guest_name, %{replaces_video_link: true} = details) do
    dgettext(
      "emails_booking",
      "Hi %{guest} - the video link you had for the meeting with %{organizer} no longer works. Please use this one instead.",
      guest: guest_name,
      organizer: details.organizer_name
    )
  end

  defp guest_intro(guest_name, details) do
    dgettext(
      "emails_booking",
      "Hi %{guest} - the video link for the meeting with %{organizer} wasn't ready earlier, so here it is.",
      guest: guest_name,
      organizer: details.organizer_name
    )
  end

  defp email(recipient, audience, appointment_details, locale, {intro, video_url}) do
    report_url = ReportLine.url(appointment_details)
    meeting_details = TemplateHelper.attendee_meeting_details(appointment_details, audience)
    date = Formatting.format_date_short(meeting_details.date, locale)
    copy = copy(appointment_details, date)

    mjml_content = """
    #{Text.centered_text(intro, padding: "8px 0 16px 0")}

    #{MeetingComponents.video_meeting_section(@intent, video_url, title: dgettext("emails_booking", "Ready to join when it's time?"), button_text: dgettext("emails_booking", "Join Video Meeting"))}

    #{MeetingComponents.meeting_details_table(meeting_details, locale)}

    #{Text.centered_text(copy.note, font_size: "14px", padding: "16px 0 0 0")}
    """

    header =
      TemplateHelper.build_organizer_details(appointment_details,
        report_url: report_url,
        intent: @intent,
        eyebrow: dgettext("emails_booking", "Video link"),
        stage_title: copy.title,
        stage_subtitle:
          dgettext("emails_booking", "Meeting with %{name}",
            name: appointment_details.organizer_name
          )
      )

    MjmlEmail.base_email(sender: Map.get(appointment_details, :email_sender))
    |> to(recipient)
    |> subject(copy.subject)
    |> html_body(TemplateHelper.compile_template(mjml_content, header))
    |> text_body(
      text_body(
        copy,
        appointment_details.organizer_name,
        meeting_details,
        {intro, video_url},
        locale
      )
    )
    |> ReportLine.put_text(report_url)
    |> attachment(
      IcsGenerator.generate_ics_update_attachment(
        appointment_details,
        Map.get(appointment_details, :ical_sequence) || 0,
        locale,
        "appointment-#{appointment_details.uid}.ics"
      )
    )
  end

  defp copy(%{replaces_video_link: true, organizer_name: name}, date) do
    %{
      subject:
        dgettext("emails_booking", "New video link - %{date} with %{name}",
          date: date,
          name: name
        ),
      title: dgettext("emails_booking", "Your video link has changed."),
      note:
        dgettext(
          "emails_booking",
          "Only the link is new. Open the attached calendar file to replace the old one in your calendar entry."
        )
    }
  end

  defp copy(%{organizer_name: name}, date) do
    %{
      subject:
        dgettext("emails_booking", "Your video link - %{date} with %{name}",
          date: date,
          name: name
        ),
      title: dgettext("emails_booking", "Your video link is ready."),
      note:
        dgettext(
          "emails_booking",
          "The time hasn't changed. Open the attached calendar file to add the link to your calendar entry."
        )
    }
  end

  defp text_body(copy, organizer_name, meeting_details, {intro, video_url}, locale) do
    meeting_details = TextBodyHelper.format_meeting_details(meeting_details, locale)
    video_section = TextBodyHelper.format_video_section(video_url, locale)

    """
    #{copy.title}

    #{intro}

    #{dgettext("emails_booking", "MEETING DETAILS:")}
    #{meeting_details}#{video_section}
    #{copy.note}

    #{organizer_name}
    """
  end
end
