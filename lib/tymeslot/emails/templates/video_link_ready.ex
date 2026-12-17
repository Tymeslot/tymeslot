defmodule Tymeslot.Emails.Templates.VideoLinkReady do
  @moduledoc """
  Email template for the join link of a meeting whose people were told about
  it before its video room existed. Role-dispatched via `render/3`.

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

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      intro =
        dgettext(
          "emails_booking",
          "Hi %{name} - the video link for our meeting wasn't ready earlier, so here it is.",
          name: appointment_details.attendee_name
        )

      email(
        {appointment_details.attendee_name, attendee_email},
        :attendee,
        appointment_details,
        locale,
        {intro, JoinUrl.for(:attendee, appointment_details)}
      )
    end)
  end

  def render(:guest, guest_email, appointment_details) do
    # Guests inherit the booker's locale, as their invitation does.
    locale = RecipientLocale.attendee_locale(appointment_details)

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      guest_name = Map.get(appointment_details, :guest_name) || guest_email
      guest_video_url = JoinUrl.for(:guest, appointment_details)

      intro =
        dgettext(
          "emails_booking",
          "Hi %{guest} - the video link for the meeting with %{organizer} wasn't ready earlier, so here it is.",
          guest: guest_name,
          organizer: appointment_details.organizer_name
        )

      email(
        {guest_name, guest_email},
        :guest,
        # The calendar entry advertises the guests' link, as the email does.
        Map.put(appointment_details, :meeting_url, guest_video_url),
        locale,
        {intro, guest_video_url}
      )
    end)
  end

  defp email(recipient, audience, appointment_details, locale, {intro, video_url}) do
    report_url = ReportLine.url(appointment_details)
    meeting_details = TemplateHelper.attendee_meeting_details(appointment_details, audience)

    mjml_content = """
    #{Text.centered_text(intro, padding: "8px 0 16px 0")}

    #{MeetingComponents.video_meeting_section(@intent, video_url, title: dgettext("emails_booking", "Ready to join when it's time?"), button_text: dgettext("emails_booking", "Join Video Meeting"))}

    #{MeetingComponents.meeting_details_table(meeting_details, locale)}

    #{Text.centered_text(unchanged_note(), font_size: "14px", padding: "16px 0 0 0")}
    """

    header =
      TemplateHelper.build_organizer_details(appointment_details,
        report_url: report_url,
        intent: @intent,
        eyebrow: dgettext("emails_booking", "Video link"),
        stage_title: dgettext("emails_booking", "Your video link is ready."),
        stage_subtitle:
          dgettext("emails_booking", "Meeting with %{name}",
            name: appointment_details.organizer_name
          )
      )

    subject =
      dgettext("emails_booking", "Your video link - %{date} with %{name}",
        date: Formatting.format_date_short(meeting_details.date, locale),
        name: appointment_details.organizer_name
      )

    MjmlEmail.base_email(sender: Map.get(appointment_details, :email_sender))
    |> to(recipient)
    |> subject(subject)
    |> html_body(TemplateHelper.compile_template(mjml_content, header))
    |> text_body(text_body(appointment_details, meeting_details, intro, video_url, locale))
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

  defp unchanged_note do
    dgettext(
      "emails_booking",
      "The time hasn't changed. Open the attached calendar file to add the link to your calendar entry."
    )
  end

  defp text_body(appointment_details, meeting_details, intro, video_url, locale) do
    meeting_details = TextBodyHelper.format_meeting_details(meeting_details, locale)
    video_section = TextBodyHelper.format_video_section(video_url, locale)

    """
    #{dgettext("emails_booking", "Your video link is ready.")}

    #{intro}

    #{dgettext("emails_booking", "MEETING DETAILS:")}
    #{meeting_details}#{video_section}
    #{unchanged_note()}

    #{appointment_details.organizer_name}
    """
  end
end
