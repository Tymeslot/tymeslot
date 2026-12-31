defmodule Tymeslot.Emails.Templates.RescheduleRequest do
  @moduledoc """
  Email template for requesting an attendee to reschedule their appointment.
  """

  import Swoosh.Email
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Meetings.AttendeeView
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting

  alias Tymeslot.Emails.Shared.{
    BookingRequestLocation,
    Buttons,
    Formatting,
    MeetingComponents,
    MjmlEmail,
    ReportLine,
    Styles,
    TemplateHelper,
    Text,
    TextBodyHelper,
    TimezoneHelper
  }

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  @intent :cancelled

  @spec render(Tymeslot.Meetings.MeetingSchema.t()) ::
          Swoosh.Email.t()
  def render(%Meeting{} = meeting) do
    meeting
    |> MeetingLinks.with_current_links()
    |> render_current()
  end

  defp render_current(%Meeting{reschedule_url: url} = meeting) when is_binary(url) do
    report_url = ReportLine.for_host(meeting.organizer_user_id, meeting: meeting.id)
    locale = RecipientLocale.attendee_locale(meeting)

    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(meeting), fn ->
      # The stored title and texts are in the organiser's language; the booker
      # reads them in theirs.
      meeting = AttendeeView.build(meeting, locale)

      attendee_time = TimezoneHelper.convert_to_attendee_timezone(meeting)

      # The appointment is cancelled, so there is no address left to arrange.
      meeting_details =
        Formatting.without_location_note(%{
          date: attendee_time,
          start_time: attendee_time,
          start_time_attendee_tz: attendee_time,
          duration: meeting.duration,
          location: meeting.location,
          location_type: BookingRequestLocation.type(meeting),
          meeting_type: meeting.meeting_type || dgettext("emails_booking_requests", "Meeting"),
          unnamed_guests: meeting.unnamed_guests
        })

      mjml_content = """
      #{Text.section_title(dgettext("emails_booking_requests", "Cancelled Appointment Details"))}
      #{MeetingComponents.meeting_details_table(meeting_details, locale)}

      <mj-text font-size="16px" color="#{Styles.ink_soft()}" line-height="24px" padding="16px 0">
        #{dgettext("emails_booking_requests", "I apologise for any inconvenience this may cause. Your current appointment has been cancelled, and I'd like to help you reschedule at your earliest convenience.")}
      </mj-text>

      #{Buttons.action_button(@intent, dgettext("emails_booking_requests", "Choose a New Time"), meeting.reschedule_url, full_width: true, size: :large)}

      <mj-text font-size="14px" color="#{Styles.ink_muted()}" line-height="20px" padding="16px 0 0 0">
        #{dgettext("emails_booking_requests", "Once you select a new slot, you'll receive a confirmation email with the updated details. If you have any questions or need to discuss alternative options, please don't hesitate to reach out.")}
      </mj-text>

      #{Text.centered_text(dgettext("emails_booking_requests", "Thank you for your understanding and flexibility."), color: Styles.ink_muted(), font_size: "14px")}
      """

      html_body =
        TemplateHelper.compile_system_template(
          mjml_content,
          dgettext("emails_booking_requests", "Reschedule Request"),
          dgettext(
            "emails_booking_requests",
            "Hi %{name}, I need to reschedule our upcoming meeting. Could you please select a new time that works for you?",
            name: meeting.attendee_name
          ),
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_booking_requests", "Reschedule"),
          stage_title: dgettext("emails_booking_requests", "Let's find a new time"),
          stage_subtitle:
            dgettext(
              "emails_booking_requests",
              "Hi %{name}, I need to reschedule our upcoming meeting.",
              name: meeting.attendee_name
            )
        )

      MjmlEmail.base_email(sender: Map.get(meeting, :email_sender))
      |> to({meeting.attendee_name, meeting.attendee_email})
      |> MjmlEmail.from_organizer(meeting.organizer_name, Map.get(meeting, :email_sender))
      |> MjmlEmail.put_reply_to(meeting.organizer_name, meeting.organizer_email)
      |> subject(
        dgettext("emails_booking_requests", "Reschedule Request: %{title} - %{date}",
          title: meeting.title,
          date: Formatting.format_date_short(attendee_time, locale)
        )
      )
      |> html_body(html_body)
      |> text_body(build_text_body(meeting, meeting_details, locale))
      |> ReportLine.put_text(report_url)
    end)
  end

  defp build_text_body(meeting, details, locale) do
    """
    #{dgettext("emails_booking_requests", "Reschedule Request")}

    #{dgettext("emails_booking_requests", "Hi %{name},", name: meeting.attendee_name)}

    #{dgettext("emails_booking_requests", "I need to reschedule our upcoming meeting. Could you please select a new time that works for you?")}

    #{dgettext("emails_booking_requests", "CANCELLED APPOINTMENT DETAILS:")}
    #{TextBodyHelper.format_meeting_details(details, locale)}

    #{dgettext("emails_booking_requests", "I apologise for any inconvenience this may cause. Your current appointment has been cancelled, and I'd like to help you reschedule at your earliest convenience.")}

    #{dgettext("emails_booking_requests", "Choose a New Time:")}
    #{meeting.reschedule_url}

    #{dgettext("emails_booking_requests", "Once you select a new slot, you'll receive a confirmation email with the updated details. If you have any questions or need to discuss alternative options, please don't hesitate to reach out.")}

    #{dgettext("emails_booking_requests", "Thank you for your understanding and flexibility.")}
    """
  end
end
