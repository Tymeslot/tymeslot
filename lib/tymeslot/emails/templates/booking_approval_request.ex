defmodule Tymeslot.Emails.Templates.BookingApprovalRequest do
  @moduledoc """
  Asks the host to approve or decline a booking request.

  Carries everything needed to decide without opening the dashboard: who is
  asking, what they said, their answers to any custom questions, the time they
  want, and the deadline after which the request lapses on its own.

  Both buttons point at the same review page. Neither acts on being followed —
  mail security scanners fetch every link in an inbound message, and a URL
  that approved on GET would fill the host's calendar with meetings they never
  saw. See `Tymeslot.Meetings.ApprovalToken`.

  Doubles as the nudge sent partway through the window: same body, different
  framing, chosen with the `:nudge` variant.

  A booking that was confirmed before and is back in the gate because the
  invitee moved it (it has a `first_announced_at`) is presented as a
  reschedule request rather than a new booking. When the caller knows the time
  it was moved from, `opts[:previous_start_time]` shows it as well.
  """

  import Swoosh.Email

  alias Tymeslot.Emails.HostClock

  alias Tymeslot.Emails.Shared.{
    Buttons,
    Formatting,
    MeetingComponents,
    MjmlEmail,
    Sanitise,
    Styles,
    TemplateHelper,
    Text,
    TextBodyHelper,
    TimezoneHelper
  }

  alias Tymeslot.Utils.DateTimeUtils
  alias TymeslotWeb.Helpers.LocaleFormat

  alias Tymeslot.BookingPages.BookedThrough
  alias Tymeslot.Emails.Shared.BookingRequestLocation
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting

  use Gettext, backend: TymeslotWeb.Gettext
  # Mailed to the host, in the host's own language.
  use TymeslotWeb.Gettext.Audience, :host

  @intent :alert

  @typedoc "First ask, or the reminder partway through the window."
  @type variant :: :request | :nudge

  @spec render(variant(), Meeting.t(), map(), String.t(), keyword()) :: Swoosh.Email.t()
  def render(variant, %Meeting{} = meeting, urls, locale, opts \\ [])
      when variant in [:request, :nudge] do
    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      kind = if rescheduled?(meeting), do: :reschedule, else: :booking
      clock = HostClock.for_meeting(meeting, locale)
      host_time = DateTimeUtils.convert_to_timezone(meeting.start_time, clock.timezone)
      attendee_time = TimezoneHelper.convert_to_attendee_timezone(meeting)
      details = meeting_details(meeting, host_time, clock)
      deadline_text = deadline_sentence(meeting, clock, locale)

      mjml_content = """
      #{MeetingComponents.attendee_info_section(@intent, %{name: meeting.attendee_name, email: meeting.attendee_email})}

      #{MeetingComponents.attendee_message_box(@intent, meeting.attendee_message)}

      #{Text.section_title(requested_time_title(kind))}
      #{MeetingComponents.meeting_details_table(details, locale)}
      #{previous_time_html(opts, clock, locale)}

      <mj-text font-size="14px" color="#{Styles.ink_muted()}" line-height="20px" padding="6px 0 0 0">
        #{Sanitise.sanitize_for_email(attendee_time_sentence(meeting, attendee_time, clock, locale))}
      </mj-text>

      #{MeetingComponents.custom_answers_section(meeting)}

      <mj-text font-size="14px" color="#{Styles.ink_muted()}" line-height="20px" padding="8px 0 16px 0">
        #{Sanitise.sanitize_for_email(deadline_text)}
      </mj-text>

      #{Buttons.action_button(:confirmed, dgettext("emails_booking_requests", "Approve"), urls.approve_url, full_width: true, size: :large)}
      #{Buttons.action_button(:cancelled, dgettext("emails_booking_requests", "Decline"), urls.decline_url, full_width: true)}

      <mj-text font-size="13px" color="#{Styles.ink_muted()}" line-height="19px" padding="16px 0 0 0">
        #{dgettext("emails_booking_requests", "Both buttons open the request for you to confirm. Nothing is decided until you choose there.")}
      </mj-text>
      """

      html_body =
        TemplateHelper.compile_system_template(
          mjml_content,
          title(variant, kind),
          preview(variant, meeting),
          intent: @intent,
          eyebrow: eyebrow(variant),
          stage_title: title(variant, kind),
          stage_subtitle: request_sentence(meeting, kind)
        )

      MjmlEmail.base_email()
      |> addressed_to_host(meeting)
      |> subject(
        subject_line(variant, kind, meeting, Formatting.format_date_short(host_time, locale))
      )
      |> html_body(html_body)
      |> text_body(
        text_body_for(
          {variant, kind},
          meeting,
          {details, attendee_time, deadline_text},
          {urls, opts, clock},
          locale
        )
      )
    end)
  end

  # To the host, with replies going to the person asking for the slot.
  defp addressed_to_host(email, meeting) do
    email
    |> to({meeting.organizer_name, meeting.organizer_email})
    |> MjmlEmail.put_reply_to(meeting.attendee_name, meeting.attendee_email)
  end

  defp eyebrow(:request), do: dgettext("emails_booking_requests", "Needs your answer")
  defp eyebrow(:nudge), do: dgettext("emails_booking_requests", "Still waiting")

  defp title(:request, :booking), do: dgettext("emails_booking_requests", "New booking request")

  defp title(:nudge, :booking),
    do: dgettext("emails_booking_requests", "Booking request still waiting")

  defp title(:request, :reschedule), do: dgettext("emails_booking_requests", "Reschedule request")

  defp title(:nudge, :reschedule),
    do: dgettext("emails_booking_requests", "Reschedule request still waiting")

  # Confirmed once already: the invitee is moving a meeting, not booking one.
  defp rescheduled?(%Meeting{first_announced_at: %DateTime{}}), do: true
  defp rescheduled?(_meeting), do: false

  defp requested_time_title(:booking), do: dgettext("emails_booking_requests", "Requested Time")

  defp requested_time_title(:reschedule),
    do: dgettext("emails_booking_requests", "Requested New Time")

  defp request_sentence(meeting, :booking) do
    dgettext("emails_booking_requests", "%{name} would like to book %{type} with you.",
      name: meeting.attendee_name,
      type: meeting.meeting_type || dgettext("emails_booking_requests", "a meeting")
    )
  end

  # The meeting type is listed in the details below, so the sentence does not
  # need it; leaving it out keeps the translations free of a spliced-in noun.
  defp request_sentence(meeting, :reschedule) do
    dgettext(
      "emails_booking_requests",
      "%{name} would like to move their confirmed booking to a new time.",
      name: meeting.attendee_name
    )
  end

  defp previous_time_text(opts, clock, locale) do
    case Keyword.get(opts, :previous_start_time) do
      %DateTime{} = previous ->
        dgettext("emails_booking_requests", "Previously scheduled for %{time}.",
          time:
            previous
            |> DateTimeUtils.convert_to_timezone(clock.timezone)
            |> Formatting.format_datetime(locale, clock.time_format)
        )

      _unknown ->
        nil
    end
  end

  defp previous_time_html(opts, clock, locale) do
    case previous_time_text(opts, clock, locale) do
      nil ->
        ""

      text ->
        """
        <mj-text font-size="14px" color="#{Styles.ink_muted()}" line-height="20px" padding="6px 0 0 0">
          #{Sanitise.sanitize_for_email(text)}
        </mj-text>
        """
    end
  end

  defp preview(:request, meeting) do
    dgettext("emails_booking_requests", "%{name} is waiting on your answer.",
      name: meeting.attendee_name
    )
  end

  defp preview(:nudge, meeting) do
    dgettext("emails_booking_requests", "%{name} is still waiting on your answer.",
      name: meeting.attendee_name
    )
  end

  defp subject_line(:request, :booking, meeting, date) do
    dgettext("emails_booking_requests", "Booking request: %{name} - %{date}",
      name: meeting.attendee_name,
      date: date
    )
  end

  defp subject_line(:nudge, :booking, meeting, date) do
    dgettext("emails_booking_requests", "Reminder - booking request: %{name} - %{date}",
      name: meeting.attendee_name,
      date: date
    )
  end

  defp subject_line(:request, :reschedule, meeting, date) do
    dgettext("emails_booking_requests", "Reschedule request: %{name} - %{date}",
      name: meeting.attendee_name,
      date: date
    )
  end

  defp subject_line(:nudge, :reschedule, meeting, date) do
    dgettext("emails_booking_requests", "Reminder - reschedule request: %{name} - %{date}",
      name: meeting.attendee_name,
      date: date
    )
  end

  # The host reads the time in their own zone and on their own clock
  # (`HostClock`). The invitee's own zone is rendered separately in
  # `attendee_time_sentence/4`, so both are visible without arithmetic.
  defp meeting_details(meeting, host_time, clock) do
    %{
      date: host_time,
      start_time: host_time,
      duration: meeting.duration,
      location: meeting.location,
      location_type: BookingRequestLocation.type(meeting),
      meeting_type: meeting.meeting_type || dgettext("emails_booking_requests", "Meeting"),
      timezone: host_time.time_zone,
      time_format: clock.time_format,
      audience: :host,
      booking_page_name: BookedThrough.name(meeting)
    }
  end

  defp booked_through_line(details) do
    case Formatting.booked_through(details) do
      nil -> ""
      line -> "\n" <> line
    end
  end

  defp attendee_time_sentence(meeting, attendee_time, clock, locale) do
    formatted = Formatting.format_datetime(attendee_time, locale, clock.time_format)
    # Named by the zone the time is actually in: an unresolvable attendee
    # zone leaves it in UTC, which must not be labelled with the failed name.
    time_with_zone =
      if attendee_time.time_zone == "Etc/UTC",
        do: formatted,
        else: "#{formatted} (#{attendee_time.time_zone})"

    dgettext("emails_booking_requests", "For %{name}, that's %{time}.",
      name: meeting.attendee_name,
      time: time_with_zone
    )
  end

  defp deadline_sentence(%Meeting{approval_deadline_at: nil} = meeting, _clock, _locale) do
    dgettext("emails_booking_requests", "The slot stays held for %{name} until you answer.",
      name: meeting.attendee_name
    )
  end

  defp deadline_sentence(%Meeting{} = meeting, clock, locale) do
    by_deadline =
      meeting.approval_deadline_at
      |> DateTimeUtils.convert_to_timezone(clock.timezone)
      |> Formatting.format_datetime(locale, clock.time_format)
      |> LocaleFormat.with_article(:none, locale)

    dgettext(
      "emails_booking_requests",
      "The slot is held until you answer. If you haven't replied by %{by_deadline}, the request lapses and %{name} is told the time is free again.",
      by_deadline: by_deadline,
      name: meeting.attendee_name
    )
  end

  defp text_body_for(
         {variant, kind},
         meeting,
         {details, attendee_time, deadline_text},
         {urls, opts, clock},
         locale
       ) do
    previous = previous_time_text(opts, clock, locale)

    """
    #{title(variant, kind)}

    #{request_sentence(meeting, kind)}

    #{dgettext("emails_booking_requests", "From:")} #{meeting.attendee_name} <#{meeting.attendee_email}>
    #{if meeting.attendee_message, do: dgettext("emails_booking_requests", "Message:") <> " " <> meeting.attendee_message, else: ""}

    #{dgettext("emails_booking_requests", "REQUESTED TIME:")}
    #{dgettext("emails_booking_requests", "Date:")} #{Formatting.format_date_short(details.date, locale)}
    #{dgettext("emails_booking_requests", "Time:")} #{Formatting.format_time(details.start_time, locale, details.time_format)}
    #{dgettext("emails_booking_requests", "Duration:")} #{Formatting.format_duration(details.duration, locale)}
    #{dgettext("emails_booking_requests", "Location:")} #{Formatting.format_location(details)}#{TextBodyHelper.location_note_line(details)}
    #{dgettext("emails_booking_requests", "Timezone:")} #{details.timezone}#{booked_through_line(details)}
    #{previous || ""}

    #{attendee_time_sentence(meeting, attendee_time, clock, locale)}
    #{TextBodyHelper.format_custom_answers(meeting, locale)}
    #{deadline_text}

    #{dgettext("emails_booking_requests", "Approve:")}
    #{urls.approve_url}

    #{dgettext("emails_booking_requests", "Decline:")}
    #{urls.decline_url}

    #{dgettext("emails_booking_requests", "Both links open the request for you to confirm. Nothing is decided until you choose there.")}
    """
  end
end
