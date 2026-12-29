defmodule Tymeslot.Emails.Templates.AppointmentCancellation do
  @moduledoc """
  Email module for sending appointment cancellation notifications.

  A group participant who gave up their own spot (`:seat_given_up`, set by
  `Tymeslot.Notifications.Email.SeatEmails`) gets their own wording:
  they cancelled, not the host, and the meeting goes on for the others, so
  there is no apology and no "this time is free again".

  Guests get their own variant: it only states that the meeting they were
  invited to will not take place, without the booker's invitation to book
  again, and its ICS attachment marks the entry in their calendar cancelled.

  The booker of a package that lost one of its dates is led to the package's
  page instead of being invited to book again.
  """

  import Swoosh.Email

  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Templates.AppointmentCancellation.RefundNotice
  alias Tymeslot.Meetings.CalendarText.IcsGenerator

  alias Tymeslot.Emails.Shared.{
    Buttons,
    Formatting,
    MeetingComponents,
    MjmlEmail,
    ReportLine,
    TemplateHelper,
    Text,
    TextBodyHelper,
    Urls
  }

  alias Tymeslot.Utils.LocaleFormat

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  # A cancellation email communicates a negative state change.
  @intent :cancelled

  # Every audience gets the details without the arranged-after-booking
  # note: a cancelled meeting has no address left to arrange.
  @spec render(
          :attendee | :organizer | :guest,
          String.t(),
          Tymeslot.Emails.EmailService.appointment_details()
        ) ::
          Swoosh.Email.t()
  def render(:attendee, attendee_email, %{seat_given_up: true} = appointment_details) do
    report_url = ReportLine.url(appointment_details)
    appointment_details = Formatting.without_location_note(appointment_details)
    locale = RecipientLocale.attendee_locale(appointment_details)

    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(appointment_details), fn ->
      meeting_details = TemplateHelper.attendee_meeting_details(appointment_details, :attendee)

      mjml_content = """
      #{Text.centered_text(seat_given_up_intro(appointment_details, locale), padding: "8px 0 16px 0")}

      #{MeetingComponents.meeting_details_table(meeting_details, locale)}

      #{Text.centered_text(dgettext("emails_booking_changes", "Would you like to book another time?"), padding: "24px 0 10px 0")}
      #{Buttons.action_button(:confirmed, dgettext("emails_booking_changes", "Book Another Time"), booking_url(appointment_details), full_width: true)}

      #{Text.system_footer_note(dgettext("emails_booking_changes", "If you added the meeting to your calendar, the attached file removes it there."))}
      """

      organizer_details =
        TemplateHelper.build_organizer_details(appointment_details,
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_booking_changes", "Cancelled"),
          stage_title: dgettext("emails_booking_changes", "Spot cancelled"),
          stage_subtitle:
            dgettext("emails_booking_changes", "with %{name}",
              name: appointment_details.organizer_name
            )
        )

      MjmlEmail.base_email(sender: Map.get(appointment_details, :email_sender))
      |> to({appointment_details.attendee_name, attendee_email})
      |> MjmlEmail.put_reply_to(
        appointment_details.organizer_name,
        appointment_details.organizer_email
      )
      |> subject(
        dgettext("emails_booking_changes", "Spot cancelled - %{date} with %{name}",
          date: Formatting.format_date_short(meeting_details.date, locale),
          name: appointment_details.organizer_name
        )
      )
      |> html_body(TemplateHelper.compile_template(mjml_content, organizer_details))
      |> text_body(text_body_seat_given_up(appointment_details, meeting_details, locale))
      |> ReportLine.put_text(report_url)
      |> attachment(cancel_ics_attachment(appointment_details, locale))
    end)
  end

  def render(:attendee, attendee_email, appointment_details) do
    report_url = ReportLine.url(appointment_details)
    appointment_details = Formatting.without_location_note(appointment_details)

    locale = RecipientLocale.attendee_locale(appointment_details)

    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(appointment_details), fn ->
      meeting_details = TemplateHelper.attendee_meeting_details(appointment_details, :attendee)

      mjml_content = """
      #{Text.centered_text(dgettext("emails_booking_changes", "Hi %{name} - our appointment has been cancelled. I'm sorry for the inconvenience.", name: appointment_details.attendee_name), padding: "8px 0 16px 0")}

      #{MeetingComponents.meeting_details_table(meeting_details, locale)}

      #{MeetingComponents.custom_answers_section(appointment_details)}

      #{attendee_next_step(appointment_details)}
      #{Text.system_footer_note(dgettext("emails_booking_changes", "If you have any questions, please don't hesitate to reach out."))}
      """

      organizer_details =
        TemplateHelper.build_organizer_details(appointment_details,
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_booking_changes", "Cancelled"),
          stage_title: dgettext("emails_booking_changes", "Meeting cancelled"),
          stage_subtitle:
            dgettext("emails_booking_changes", "with %{name}",
              name: appointment_details.organizer_name
            )
        )

      html_body = TemplateHelper.compile_template(mjml_content, organizer_details)

      date_short = Formatting.format_date_short(meeting_details.date, locale)

      MjmlEmail.base_email(sender: Map.get(appointment_details, :email_sender))
      |> to({appointment_details.attendee_name, attendee_email})
      |> MjmlEmail.put_reply_to(
        appointment_details.organizer_name,
        appointment_details.organizer_email
      )
      |> subject(
        dgettext("emails_booking_changes", "Meeting Cancelled - %{date} with %{name}",
          date: date_short,
          name: appointment_details.organizer_name
        )
      )
      |> html_body(html_body)
      |> text_body(text_body_attendee(appointment_details, meeting_details, locale))
      |> ReportLine.put_text(report_url)
      |> attachment(cancel_ics_attachment(appointment_details, locale))
    end)
  end

  def render(:guest, guest_email, appointment_details) do
    report_url = ReportLine.url(appointment_details)
    appointment_details = Formatting.without_location_note(appointment_details)

    # Guests inherit the booker's locale, as their invitation does.
    locale = RecipientLocale.attendee_locale(appointment_details)

    RecipientLocale.with_guest(locale, RecipientLocale.guest_form(appointment_details), fn ->
      guest_name = Map.get(appointment_details, :guest_name) || guest_email

      meeting_details = TemplateHelper.attendee_meeting_details(appointment_details, :guest)

      mjml_content = """
      #{Text.centered_text(guest_intro(appointment_details, guest_name), padding: "8px 0 16px 0")}

      #{MeetingComponents.meeting_details_table(meeting_details, locale)}

      #{Text.system_footer_note(dgettext("emails_booking_changes", "You don't need to do anything. If you added the meeting to your calendar, the attached file marks it as cancelled there."))}
      """

      organizer_details =
        TemplateHelper.build_organizer_details(appointment_details,
          report_url: report_url,
          intent: @intent,
          eyebrow: dgettext("emails_booking_changes", "Cancelled"),
          stage_title: dgettext("emails_booking_changes", "Meeting cancelled"),
          stage_subtitle:
            dgettext("emails_booking_changes", "with %{name}",
              name: appointment_details.organizer_name
            )
        )

      html_body = TemplateHelper.compile_template(mjml_content, organizer_details)
      date_short = Formatting.format_date_short(meeting_details.date, locale)

      MjmlEmail.base_email(sender: Map.get(appointment_details, :email_sender))
      |> to({guest_name, guest_email})
      |> MjmlEmail.put_reply_to(
        appointment_details.organizer_name,
        appointment_details.organizer_email
      )
      |> subject(
        dgettext("emails_booking_changes", "Meeting Cancelled - %{date} with %{name}",
          date: date_short,
          name: appointment_details.organizer_name
        )
      )
      |> html_body(html_body)
      |> text_body(text_body_guest(appointment_details, meeting_details, guest_name, locale))
      |> ReportLine.put_text(report_url)
      |> attachment(cancel_ics_attachment(appointment_details, locale))
    end)
  end

  def render(:organizer, organizer_email, appointment_details) do
    appointment_details = Formatting.without_location_note(appointment_details)

    RecipientLocale.with_host(organizer_locale(appointment_details), fn ->
      refund_notice = RefundNotice.build(appointment_details)
      meeting_details = TemplateHelper.organizer_meeting_details(appointment_details)

      mjml_content = """
      #{Text.centered_text(organizer_cancelled_line(appointment_details), padding: "8px 0 16px 0")}

      #{MeetingComponents.meeting_details_table(meeting_details, organizer_locale(appointment_details))}

      #{MeetingComponents.custom_answers_section(appointment_details)}

      #{RefundNotice.html(refund_notice)}

      #{Text.system_footer_note(organizer_notified_line(appointment_details))}
      """

      organizer_details =
        TemplateHelper.build_organizer_details(appointment_details,
          intent: @intent,
          eyebrow: dgettext("emails_booking_changes", "Cancelled"),
          stage_title: dgettext("emails_booking_changes", "Meeting cancelled"),
          stage_subtitle: organizer_stage_subtitle(appointment_details)
        )

      html_body = TemplateHelper.compile_template(mjml_content, organizer_details)

      MjmlEmail.base_organizer_email(organizer_email, appointment_details)
      |> subject(
        organizer_subject(
          appointment_details,
          Formatting.format_date_short(
            meeting_details.date,
            organizer_locale(appointment_details)
          )
        )
      )
      |> html_body(html_body)
      |> text_body(text_body_organizer(appointment_details, meeting_details, refund_notice))
    end)
  end

  defp text_body_attendee(appointment_details, meeting_details, locale) do
    meeting_details = TextBodyHelper.format_meeting_details(meeting_details, locale)
    custom_answers = TextBodyHelper.format_custom_answers(appointment_details, locale)

    """
    #{dgettext("emails_booking_changes", "Meeting Cancelled")}

    #{dgettext("emails_booking_changes", "Hi %{name},", name: appointment_details.attendee_name)}

    #{dgettext("emails_booking_changes", "We're writing to confirm that your appointment has been cancelled.")}

    #{dgettext("emails_booking_changes", "CANCELLED APPOINTMENT DETAILS:")}
    #{dgettext("emails_booking_changes", "Meeting with:")} #{appointment_details.organizer_name}
    #{meeting_details}#{custom_answers}

    #{attendee_next_step_text(appointment_details)}

    #{dgettext("emails_booking_changes", "If you have any questions, please don't hesitate to reach out.")}
    """
  end

  defp attendee_next_step_text(%{package_url: url}) when is_binary(url) do
    """
    #{package_note()}
    #{dgettext("emails", "Manage your package:")} #{url}\
    """
  end

  defp attendee_next_step_text(appointment_details) do
    """
    #{dgettext("emails_booking_changes", "This time slot is now available for booking again.")}

    #{dgettext("emails_booking_changes", "Would you like to schedule a new appointment?")}
    #{dgettext("emails_booking_changes", "Visit:")} #{booking_url(appointment_details)}\
    """
  end

  # A group participant who gave up their own spot: nothing to apologise
  # for, and no slot freed for booking (the others still hold it). When they
  # were the last one on it the meeting is off, so it is not said to go ahead.
  defp seat_given_up_intro(appointment_details, locale) do
    given_up =
      dgettext(
        "emails_booking_changes",
        "Hi %{name} - you've given up your spot in %{meeting} on %{on_date}.",
        name: appointment_details.attendee_name,
        meeting: appointment_details.meeting_type || appointment_details.title,
        on_date:
          appointment_details.start_time_attendee_tz
          |> Formatting.format_datetime(locale)
          |> LocaleFormat.with_article(:none, locale)
      )

    case goes_ahead_line(appointment_details) do
      nil -> given_up
      line -> given_up <> " " <> line
    end
  end

  defp goes_ahead_line(%{slot_freed: true}), do: nil

  defp goes_ahead_line(_appointment_details),
    do: dgettext("emails_booking_changes", "The meeting goes ahead for the others.")

  defp text_body_seat_given_up(appointment_details, meeting_details, locale) do
    meeting_details = TextBodyHelper.format_meeting_details(meeting_details, locale)

    """
    #{dgettext("emails_booking_changes", "Spot cancelled")}

    #{seat_given_up_intro(appointment_details, locale)}

    #{dgettext("emails_booking_changes", "CANCELLED SPOT:")}
    #{dgettext("emails_booking_changes", "Meeting with:")} #{appointment_details.organizer_name}
    #{meeting_details}

    #{dgettext("emails_booking_changes", "Would you like to book another time?")}
    #{dgettext("emails_booking_changes", "Visit:")} #{booking_url(appointment_details)}
    """
  end

  # Whoever put the guest on the meeting is the one named as inviting them
  # (see `Tymeslot.Meetings.GuestSchema.inviter/1`).
  defp guest_intro(%{guest_invited_by: :organizer} = appointment_details, guest_name) do
    dgettext(
      "emails_booking_changes",
      "Hi %{guest} - the meeting %{organizer} invited you to has been cancelled.",
      guest: guest_name,
      organizer: appointment_details.organizer_name
    )
  end

  defp guest_intro(appointment_details, guest_name) do
    dgettext(
      "emails_booking_changes",
      "Hi %{guest} - the meeting with %{organizer} that %{booker} invited you to has been cancelled.",
      guest: guest_name,
      organizer: appointment_details.organizer_name,
      booker: appointment_details.attendee_name
    )
  end

  defp guest_cancelled_line(%{guest_invited_by: :organizer} = appointment_details) do
    dgettext(
      "emails_booking_changes",
      "The meeting %{organizer} invited you to has been cancelled.",
      organizer: appointment_details.organizer_name
    )
  end

  defp guest_cancelled_line(appointment_details) do
    dgettext(
      "emails_booking_changes",
      "The meeting with %{organizer} that %{booker} invited you to has been cancelled.",
      organizer: appointment_details.organizer_name,
      booker: appointment_details.attendee_name
    )
  end

  defp text_body_guest(appointment_details, meeting_details, guest_name, locale) do
    meeting_details = TextBodyHelper.format_meeting_details(meeting_details, locale)

    """
    #{dgettext("emails_booking_changes", "Meeting Cancelled")}

    #{dgettext("emails_booking_changes", "Hi %{guest},", guest: guest_name)}

    #{guest_cancelled_line(appointment_details)}

    #{dgettext("emails_booking_changes", "CANCELLED APPOINTMENT DETAILS:")}
    #{meeting_details}

    #{dgettext("emails_booking_changes", "You don't need to do anything. If you added the meeting to your calendar, the attached file marks it as cancelled there.")}
    """
  end

  # One date of a package lost: the booker still has the others, so they are
  # led to those and not asked to book again. The page is what says which are
  # left, since the whole package may be going, a date at a time.
  defp attendee_next_step(%{package_url: url} = appointment_details) when is_binary(url) do
    """
    #{Text.centered_text(package_note(), padding: "24px 0 10px 0")}
    #{Buttons.action_button(:confirmed, TemplateHelper.package_action(appointment_details).text, url, full_width: true)}
    """
  end

  defp attendee_next_step(appointment_details) do
    """
    #{Text.centered_text(dgettext("emails_booking_changes", "Would you like to schedule a new appointment?"), padding: "24px 0 10px 0")}
    #{Buttons.action_button(:confirmed, dgettext("emails_booking_changes", "Schedule New Appointment"), booking_url(appointment_details), full_width: true)}

    #{Text.system_footer_note(dgettext("emails_booking_changes", "This time slot is now available for booking again."))}
    """
  end

  defp package_note,
    do:
      dgettext(
        "emails_booking_changes",
        "This was one date of your package. The package's page shows the dates that still go ahead."
      )

  # Detail maps built by hand rather than by `AppointmentBuilder` may carry no
  # booking URL; fall back to the app root so the CTA is never empty.
  defp booking_url(appointment_details) do
    Map.get(appointment_details, :booking_url) || Urls.get_app_url()
  end

  defp organizer_locale(appointment_details),
    do: RecipientLocale.organizer_locale(appointment_details)

  # Builds a `METHOD:PUBLISH` + `STATUS:CANCELLED` ICS attachment so the
  # attendee's calendar client shows the event as cancelled. We avoid iTIP
  # `METHOD:CANCEL` on the wire to keep recipient MTAs (Zimbra, Nextcloud,
  # iCloud) from auto-processing the attachment and firing extra notifications
  # — see issue #41. Sequence bumps the last-known value so the cancellation
  # supersedes any prior entry in the calendar.
  defp cancel_ics_attachment(appointment_details, locale) do
    current_sequence = Map.get(appointment_details, :ical_sequence) || 0

    IcsGenerator.generate_ics_cancel_attachment(
      appointment_details,
      current_sequence + 1,
      locale,
      "appointment-#{appointment_details.uid}.ics"
    )
  end

  defp text_body_organizer(appointment_details, meeting_details, refund_notice) do
    meeting_details =
      TextBodyHelper.format_meeting_details(
        meeting_details,
        organizer_locale(appointment_details)
      )

    attendee_info =
      TextBodyHelper.format_attendee_info(
        appointment_details,
        organizer_locale(appointment_details)
      )

    custom_answers =
      TextBodyHelper.format_custom_answers(
        appointment_details,
        organizer_locale(appointment_details)
      )

    """
    #{dgettext("emails_booking_changes", "Meeting Cancelled")}

    #{organizer_cancelled_line(appointment_details)}

    #{dgettext("emails_booking_changes", "CANCELLED APPOINTMENT DETAILS:")}
    #{meeting_details}#{attendee_info}#{custom_answers}#{RefundNotice.text(refund_notice)}

    #{organizer_notified_line(appointment_details)}
    """
  end

  # A meeting the host manages is named after itself and told to its guests:
  # nobody booked it (`AppointmentBuilder.organizer_copy/2`).
  defp organizer_cancelled_line(%{host_managed: true} = appointment_details) do
    dgettext("emails_booking_changes", "%{title} has been cancelled.",
      title: appointment_details.attendee_name
    )
  end

  defp organizer_cancelled_line(appointment_details) do
    dgettext("emails_booking_changes", "The appointment with %{name} has been cancelled.",
      name: appointment_details.attendee_name
    )
  end

  defp organizer_notified_line(%{host_managed: true}),
    do: dgettext("emails_booking_changes", "Your guests have been notified of the cancellation.")

  defp organizer_notified_line(_appointment_details),
    do: dgettext("emails_booking_changes", "The attendee has been notified of the cancellation.")

  defp organizer_stage_subtitle(%{host_managed: true} = appointment_details),
    do: appointment_details.attendee_name

  defp organizer_stage_subtitle(appointment_details) do
    dgettext("emails_booking_changes", "with %{name}", name: appointment_details.attendee_name)
  end

  defp organizer_subject(%{host_managed: true} = appointment_details, date) do
    dgettext("emails_booking_changes", "Meeting Cancelled - %{date}: %{title}",
      date: date,
      title: appointment_details.attendee_name
    )
  end

  defp organizer_subject(appointment_details, date) do
    dgettext("emails_booking_changes", "Meeting Cancelled - %{date} with %{name}",
      date: date,
      name: appointment_details.attendee_name
    )
  end
end
