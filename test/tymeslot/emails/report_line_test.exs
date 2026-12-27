defmodule Tymeslot.Emails.ReportLineTest do
  @moduledoc """
  The "Received this email unexpectedly?" line: present in the footer and the
  plain-text body of every email a host's account sends to someone else while
  abuse reports are on, naming the meeting or poll, in the recipient's
  language, and absent from the host's own copy and while reports are off.

  Every template wires the line by hand, so the tables below render each
  clause that sends to a guest, and each that sends to the host.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :security

  import Tymeslot.AbuseReportTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailTestHelpers
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers
  import Tymeslot.Test.AppUrl

  alias Ecto.UUID
  alias Swoosh.Email
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.Shared.ReportLine
  alias Tymeslot.Emails.Templates.BookingPaymentRefunded.RefundContext
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.EmailWorker

  alias Tymeslot.Emails.Templates.{
    AppointmentCancellation,
    AppointmentConfirmation,
    AppointmentReminder,
    AppointmentRescheduled,
    BookingEmailVerification,
    BookingPaymentRefunded,
    BookingRequestOutcome,
    BookingRequestReceived,
    CalendarInvitation,
    EventUpdateNotification,
    MeetingEndChanged,
    PollCancelled,
    PollDeadlineReminder,
    PollInvitation,
    PollNewTimes,
    PollParticipantLink,
    PollVoteReceipt,
    RescheduleRequest,
    RescheduleRequestLapsed,
    SeriesCancellation,
    SeriesConfirmation,
    SeriesRequest,
    SeriesRequestOutcome,
    VideoLinkReady
  }

  @line "Received this email unexpectedly?"
  @guest "guest@example.com"
  @voting_url "https://tymeslot.example.com/p/vote-token"

  defp booked(username) do
    %{user: user} = create_user_with_profile(%{username: username})
    meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})
    {meeting, AppointmentBuilder.from_meeting(meeting)}
  end

  defp username, do: "line-host-#{System.unique_integer([:positive])}"

  # Whether `email` carries the line linking `url`, in its footer and its
  # plain-text body.
  defp carries_line?(%Email{html_body: html, text_body: text}, url),
    do: html =~ @line and html =~ ~s(href="#{url}") and text =~ "#{@line} Report it: #{url}"

  defp carries_any_line?(%Email{html_body: html, text_body: text}),
    do: html =~ @line or text =~ @line

  describe "the line itself" do
    test "links the report form from the footer and the text body" do
      url = "https://example.com/report/jo?meeting=m-1"

      assert ReportLine.mjml(url) =~ ~s(href="https://example.com/report/jo?meeting=m-1")
      assert ReportLine.mjml(url) =~ @line
      assert ReportLine.text(url) == "\n\n#{@line} Report it: #{url}"
    end

    test "renders nothing without a URL, or for one that is not safe to link" do
      assert ReportLine.mjml(nil) == ""
      assert ReportLine.mjml("javascript:alert(1)") == ""
      assert ReportLine.text(nil) == ""
    end

    test "appends to a text body, leaving it alone without a URL" do
      email = Email.text_body(Email.new(), "Body")

      assert ReportLine.put_text(email, nil).text_body == "Body"
      assert ReportLine.put_text(email, "https://example.com/r").text_body =~ ~r/^Body\n\n/
    end
  end

  describe "for_host/2" do
    test "is nil while reports are off, without reading the profile" do
      %{user: user} = create_user_with_profile(%{username: username()})
      ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

      assert ReportLine.for_host(user.id, poll: "t") == nil
      refute_received {[:tymeslot, :repo, :query], ^ref, _measurements, _metadata}
    end

    test "names the host's page and the poll while reports are on" do
      enable_abuse_reports()
      %{user: user} = create_user_with_profile(%{username: "poll-host"})

      assert ReportLine.for_host(user.id, poll: "tok") =~ ~r{/report/poll-host\?poll=tok$}
      assert ReportLine.for_host(nil, poll: "tok") == nil
    end
  end

  describe "every email to a guest, while reports are on" do
    setup do
      enable_abuse_reports()
      name = username()
      %{user: host} = create_user_with_profile(%{username: name})
      report_url = "#{app_url()}/report/#{name}"

      poll = insert(:poll, user: host)
      slot = insert(:poll_time_slot, poll: poll)
      poll = Repo.preload(poll, :time_slots)

      invitee =
        :poll_participant
        |> insert(poll: poll, email: @guest, locale: "en")
        |> Repo.preload(:votes)

      %{
        host: host,
        page_url: report_url,
        meeting_url: "#{report_url}?meeting=m-1",
        poll_url: "#{report_url}?poll=#{poll.token}",
        poll: poll,
        slot: slot,
        invitee: invitee
      }
    end

    test "carries the line, naming the meeting or poll", ctx do
      # `original_end_time` is the end MeetingEndChanged reports a change from.
      details =
        build_appointment_details(%{
          abuse_report_url: ctx.meeting_url,
          original_end_time: ~U[2026-01-15 14:45:00Z]
        })

      series = build_series_details(3, %{abuse_report_url: ctx.meeting_url})
      meeting = held_meeting(ctx.host)
      meeting_url = "#{ctx.page_url}?meeting=#{meeting.id}"

      emails = [
        {"AppointmentConfirmation :attendee",
         AppointmentConfirmation.render(:attendee, @guest, details), ctx.meeting_url},
        {"AppointmentConfirmation :guest",
         AppointmentConfirmation.render(:guest, @guest, details), ctx.meeting_url},
        {"AppointmentReminder :attendee", AppointmentReminder.render(:attendee, @guest, details),
         ctx.meeting_url},
        {"AppointmentReminder :guest", AppointmentReminder.render(:guest, @guest, details),
         ctx.meeting_url},
        {"AppointmentRescheduled :attendee",
         AppointmentRescheduled.render(:attendee, @guest, details), ctx.meeting_url},
        {"AppointmentRescheduled :guest", AppointmentRescheduled.render(:guest, @guest, details),
         ctx.meeting_url},
        {"AppointmentCancellation :attendee",
         AppointmentCancellation.render(:attendee, @guest, details), ctx.meeting_url},
        {"AppointmentCancellation :attendee, seat given up",
         AppointmentCancellation.render(
           :attendee,
           @guest,
           Map.put(details, :seat_given_up, true)
         ), ctx.meeting_url},
        {"AppointmentCancellation :guest",
         AppointmentCancellation.render(:guest, @guest, details), ctx.meeting_url},
        {"VideoLinkReady :attendee", VideoLinkReady.render(:attendee, @guest, details),
         ctx.meeting_url},
        {"VideoLinkReady :guest", VideoLinkReady.render(:guest, @guest, details),
         ctx.meeting_url},
        {"MeetingEndChanged :attendee", MeetingEndChanged.render(:attendee, @guest, details),
         ctx.meeting_url},
        {"MeetingEndChanged :guest", MeetingEndChanged.render(:guest, @guest, details),
         ctx.meeting_url},
        {"SeriesConfirmation :attendee", SeriesConfirmation.render(:attendee, @guest, series),
         ctx.meeting_url},
        {"SeriesRequest :attendee", SeriesRequest.render(:attendee, @guest, series),
         ctx.meeting_url},
        {"SeriesCancellation :attendee", SeriesCancellation.render(:attendee, @guest, series),
         ctx.meeting_url},
        {"SeriesRequestOutcome :declined", SeriesRequestOutcome.render(:declined, @guest, series),
         ctx.meeting_url},
        {"SeriesRequestOutcome :expired", SeriesRequestOutcome.render(:expired, @guest, series),
         ctx.meeting_url},
        {"BookingPaymentRefunded", BookingPaymentRefunded.render(refund(ctx.meeting_url)),
         ctx.meeting_url},
        {"BookingRequestReceived", BookingRequestReceived.render(meeting), meeting_url},
        {"BookingRequestOutcome :declined", BookingRequestOutcome.render(:declined, meeting),
         meeting_url},
        {"BookingRequestOutcome :expired", BookingRequestOutcome.render(:expired, meeting),
         meeting_url},
        {"RescheduleRequest", RescheduleRequest.render(meeting), meeting_url},
        {"RescheduleRequestLapsed", RescheduleRequestLapsed.render(meeting), meeting_url},
        {"BookingEmailVerification",
         BookingEmailVerification.render(meeting, "https://tymeslot.example.com/verify/t"),
         meeting_url},
        {"BookingEmailVerification seat",
         BookingEmailVerification.render_seat(meeting, seat(), "https://tymeslot.example.com/v"),
         meeting_url},
        {"CalendarInvitation",
         CalendarInvitation.render(
           @guest,
           build_invitation_details(%{organizer_user_id: ctx.host.id})
         ), ctx.page_url},
        {"EventUpdateNotification",
         EventUpdateNotification.render(
           @guest,
           build_event_update_details(%{organizer_user_id: ctx.host.id})
         ), ctx.page_url},
        {"PollInvitation", PollInvitation.render(ctx.poll, ctx.invitee, @voting_url),
         ctx.poll_url},
        {"PollParticipantLink", PollParticipantLink.render(ctx.poll, ctx.invitee, @voting_url),
         ctx.poll_url},
        {"PollVoteReceipt", PollVoteReceipt.render(ctx.poll, ctx.invitee, @voting_url),
         ctx.poll_url},
        {"PollDeadlineReminder", PollDeadlineReminder.render(ctx.poll, ctx.invitee, @voting_url),
         ctx.poll_url},
        {"PollNewTimes", PollNewTimes.render(ctx.poll, ctx.invitee, [ctx.slot], @voting_url),
         ctx.poll_url},
        {"PollCancelled", PollCancelled.render(ctx.poll, ctx.invitee), ctx.poll_url}
      ]

      assert for({name, email, url} <- emails, not carries_line?(email, url), do: name) == []
    end

    test "carries it in the recipient's language", ctx do
      details =
        build_appointment_details(%{abuse_report_url: ctx.meeting_url, attendee_locale: "de"})

      email = AppointmentConfirmation.render(:guest, @guest, details)

      assert email.html_body =~ "Haben Sie diese E-Mail unerwartet erhalten?"

      assert email.text_body =~
               "Haben Sie diese E-Mail unerwartet erhalten? Melden Sie sie: #{ctx.meeting_url}"

      refute carries_any_line?(email)
    end
  end

  # The uid is the booker's own key to the booking: whoever holds it can
  # cancel or move it.
  describe "every email to a meeting's guest" do
    test "keeps the booking's uid out of its bodies and attachments" do
      enable_abuse_reports()
      %{user: host} = create_user_with_profile(%{username: username()})

      meeting =
        insert_meeting_for_user(host, %{
          uid: UUID.generate(),
          meeting_url: "https://meet.example.com/room"
        })

      {:ok, [guest]} = Guests.create_for_meeting(meeting.id, [@guest])

      details =
        meeting
        |> AppointmentBuilder.from_meeting()
        |> Map.put(:original_end_time, DateTime.add(meeting.end_time, -15, :minute))
        |> GuestNotifications.guest_details(guest)

      templates = [
        AppointmentConfirmation,
        AppointmentReminder,
        AppointmentRescheduled,
        VideoLinkReady,
        MeetingEndChanged,
        AppointmentCancellation
      ]

      emails = for template <- templates, do: {template, template.render(:guest, @guest, details)}

      assert Enum.reject(emails, fn {_template, email} ->
               carries_line?(email, details.abuse_report_url)
             end) == []

      assert Enum.any?(emails, fn {_template, email} -> sent_text(email) =~ "BEGIN:VEVENT" end)

      assert for({template, email} <- emails, sent_text(email) =~ meeting.uid, do: template) == []
    end
  end

  # Everything readable in `email`. A calendar file folds its long lines,
  # which would hide a value split over two.
  defp sent_text(%Email{} = email) do
    entries =
      for %{content_type: "text/calendar" <> _rest} = file <- email.attachments,
          do: [file.filename, " ", String.replace(file.data, "\r\n ", ""), " "]

    IO.iodata_to_binary([email.subject, " ", email.html_body, " ", email.text_body, " ", entries])
  end

  describe "the host's own copy" do
    test "carries no line, even with the URL in its payload" do
      enable_abuse_reports()
      url = "https://tymeslot.example.com/report/#{username()}?meeting=m-1"
      details = build_appointment_details(%{abuse_report_url: url})
      host = "host@example.com"

      series =
        build_series_details(3, %{
          abuse_report_url: url,
          approval_urls: %{
            approve_url: "https://tymeslot.example.com/series-request/tok?intent=approve",
            decline_url: "https://tymeslot.example.com/series-request/tok?intent=decline"
          }
        })

      emails = [
        {"AppointmentConfirmation", AppointmentConfirmation.render(:organizer, host, details)},
        {"AppointmentReminder", AppointmentReminder.render(:organizer, host, details)},
        {"AppointmentRescheduled", AppointmentRescheduled.render(:organizer, host, details)},
        {"AppointmentCancellation", AppointmentCancellation.render(:organizer, host, details)},
        {"SeriesConfirmation", SeriesConfirmation.render(:organizer, host, series)},
        {"SeriesRequest", SeriesRequest.render(:organizer, host, series)},
        {"SeriesCancellation", SeriesCancellation.render(:organizer, host, series)}
      ]

      assert for({name, email} <- emails, carries_any_line?(email), do: name) == []
    end
  end

  describe "a meeting's emails" do
    test "carry the URL the meeting payload names" do
      enable_abuse_reports()
      {meeting, details} = booked("line-host")

      assert details.abuse_report_url =~ ~r{/report/line-host\?meeting=#{meeting.id}$}
    end

    test "carry no line while reports are off" do
      {_meeting, details} = booked("quiet-host")

      assert details.abuse_report_url == nil

      email = AppointmentConfirmation.render(:attendee, "booker@example.com", details)

      refute carries_any_line?(email)
    end

    @tag :integration
    test "reach the booker with the line, and the host without it" do
      enable_abuse_reports()
      with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
      name = username()
      %{user: user} = create_user_with_profile(%{username: name})

      meeting =
        insert_meeting_for_user(user, %{
          attendee_email: "booker@example.com",
          organizer_email: "host@example.com"
        })

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      by_recipient = Map.new(delivered(2), &{&1.to |> hd() |> elem(1), &1})

      assert carries_line?(
               by_recipient["booker@example.com"],
               "#{app_url()}/report/#{name}?meeting=#{meeting.id}"
             )

      refute carries_any_line?(by_recipient["host@example.com"])
    end
  end

  defp delivered(count) do
    for _email <- 1..count do
      assert_receive {:email, email}
      email
    end
  end

  # A booking held for the host's approval, as the request emails expect it.
  defp held_meeting(host) do
    %Meeting{
      id: UUID.generate(),
      uid: "held-#{System.unique_integer([:positive])}",
      organizer_user_id: host.id,
      title: "Strategy call",
      meeting_type: "Strategy call",
      start_time: ~U[2026-09-01 13:00:00Z],
      end_time: ~U[2026-09-01 13:30:00Z],
      duration: 30,
      location: "Video Call",
      organizer_name: "Sam Host",
      organizer_email: "sam@example.com",
      attendee_name: "Alex Guest",
      attendee_email: @guest,
      attendee_timezone: "Europe/Ljubljana",
      attendee_locale: "en",
      cancel_url: "https://tymeslot.example.com/meeting/cancel/held",
      reschedule_url: "https://tymeslot.example.com/meeting/reschedule/held",
      approval_deadline_at: ~U[2026-08-30 09:00:00Z],
      verification_deadline_at: ~U[2026-08-30 10:30:00Z],
      status: :awaiting_approval
    }
  end

  defp seat do
    %ParticipantSchema{
      name: "Mia Seat",
      email: @guest,
      timezone: "America/New_York",
      locale: "en",
      management_token: "management-token",
      verification_deadline_at: ~U[2026-08-30 10:30:00Z]
    }
  end

  defp refund(report_url) do
    %RefundContext{
      attendee_email: @guest,
      attendee_name: "Alice",
      host_name: "Bob Host",
      meeting_title: "Discovery Call",
      amount_cents: 5000,
      refunded_amount_cents: 5000,
      currency: "eur",
      is_full_refund?: true,
      locale: "en",
      abuse_report_url: report_url
    }
  end
end
