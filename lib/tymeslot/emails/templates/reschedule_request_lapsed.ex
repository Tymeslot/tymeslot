defmodule Tymeslot.Emails.Templates.RescheduleRequestLapsed do
  @moduledoc """
  Tells an attendee that the host's request to pick a new time has lapsed
  unanswered (`Tymeslot.Bookings.RescheduleRequestExpiry`), so nothing is
  booked any more, and points them at the page to book it again from
  (`Tymeslot.BookingPages.rebooking_address/2`).

  Rendered from the meeting as its recipient sees it
  (`Tymeslot.Meetings.Recipient.as_seen_by/2`), so a group participant gets
  their own name, language and calendar identity. It carries a cancellation
  `.ics` for that identity: the request email told the attendee their time
  was off but sent nothing to their calendar, so the entry the confirmation
  put there would otherwise stay.
  """

  import Swoosh.Email

  alias Tymeslot.BookingPages
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Meetings.AttendeeView

  alias Tymeslot.Emails.Shared.{
    BookingRequestLocation,
    Buttons,
    Formatting,
    MeetingComponents,
    MjmlEmail,
    ReportLine,
    Sanitise,
    Styles,
    TemplateHelper,
    Text,
    TextBodyHelper,
    TimezoneHelper
  }

  alias Tymeslot.Meetings.CalendarText.IcsGenerator
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.UrlBuilder

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  @intent :cancelled

  @spec render(Meeting.t()) :: Swoosh.Email.t()
  def render(%Meeting{} = meeting) do
    report_url = ReportLine.for_host(meeting.organizer_user_id, meeting: meeting.uid)
    locale = RecipientLocale.attendee_locale(meeting)
    booking_page_url = booking_page_url(meeting)

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      # The stored title and texts are in the organiser's language; the
      # attendee reads them in theirs.
      meeting = AttendeeView.build(meeting, locale)
      attendee_time = TimezoneHelper.convert_to_attendee_timezone(meeting)

      details =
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
      #{Text.section_title(dgettext("emails_booking_requests", "Original Time"))}
      #{MeetingComponents.meeting_details_table(details, locale)}

      <mj-text font-size="16px" color="#{Styles.ink_soft()}" line-height="24px" padding="16px 0">
        #{Sanitise.sanitize_for_email(explanation(meeting))}
      </mj-text>

      #{Buttons.action_button(:confirmed, book_again_label(), booking_page_url, full_width: true)}
      """

      html_body =
        TemplateHelper.compile_system_template(
          mjml_content,
          headline(),
          preheader(meeting),
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_booking_requests", "No longer held"),
          stage_title: headline(),
          stage_subtitle: preheader(meeting)
        )

      MjmlEmail.base_email(sender: Map.get(meeting, :email_sender))
      |> to({meeting.attendee_name, meeting.attendee_email})
      |> MjmlEmail.from_organizer(meeting.organizer_name, Map.get(meeting, :email_sender))
      |> MjmlEmail.put_reply_to(meeting.organizer_name, meeting.organizer_email)
      |> subject(
        dgettext("emails_booking_requests", "Reschedule request lapsed: %{title} - %{date}",
          title: meeting.title,
          date: Formatting.format_date_short(attendee_time, locale)
        )
      )
      |> html_body(html_body)
      |> text_body(text_body_for(meeting, details, booking_page_url, locale))
      |> ReportLine.put_text(report_url)
      |> attachment(cancellation_ics(meeting, locale))
    end)
  end

  # The application's root for a host without a username.
  defp booking_page_url(meeting) do
    meeting
    |> BookingPages.rebooking_address(organizer_profile(meeting))
    |> UrlBuilder.booking_url()
  end

  defp organizer_profile(%{organizer_user_id: nil}), do: nil

  defp organizer_profile(%{organizer_user_id: user_id}) do
    case Profiles.get_profile_by_user_id(user_id) do
      {:ok, profile} -> profile
      {:error, :not_found} -> nil
    end
  end

  defp headline, do: dgettext("emails_booking_requests", "Reschedule Request Lapsed")

  defp book_again_label, do: dgettext("emails_booking_requests", "Book a new time")

  defp preheader(meeting) do
    dgettext(
      "emails_booking_requests",
      "Hi %{name}, the request to pick a new time has lapsed.",
      name: meeting.attendee_name
    )
  end

  defp explanation(meeting) do
    dgettext(
      "emails_booking_requests",
      "%{organizer} asked you to pick a new time for this meeting, and that request has now lapsed. The original time had already been cancelled, so nothing is booked. If you'd still like to meet, you can book a new time from the booking page.",
      organizer: meeting.organizer_name
    )
  end

  defp text_body_for(meeting, details, booking_page_url, locale) do
    """
    #{headline()}

    #{dgettext("emails_booking_requests", "Hi %{name},", name: meeting.attendee_name)}

    #{explanation(meeting)}

    #{dgettext("emails_booking_requests", "ORIGINAL TIME:")}
    #{TextBodyHelper.format_meeting_details(details, locale)}

    #{book_again_label()}: #{booking_page_url}
    """
  end

  # `METHOD:PUBLISH` + `STATUS:CANCELLED` for the calendar identity the
  # confirmation used, at the next sequence, as `BookingRequestOutcome` sends.
  defp cancellation_ics(meeting, locale) do
    IcsGenerator.generate_ics_cancel_attachment(
      # The `.ics` UID is the calendar identity, never the booking's
      # capability-bearing `uid`.
      meeting |> Map.from_struct() |> Map.put(:uid, meeting.calendar_uid),
      meeting.ical_sequence + 1,
      locale,
      "appointment-#{meeting.calendar_uid}.ics"
    )
  end
end
