defmodule Tymeslot.Emails.ReportLineTest do
  @moduledoc """
  The "Received this email unexpectedly?" line: present in the footer and the
  plain-text body of an email a host's account sends to someone else while
  abuse reports are on, naming the meeting or poll, and absent from the
  host's own copy and while reports are off.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers

  alias Swoosh.Email
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.Shared.ReportLine
  alias Tymeslot.Emails.Templates.{AppointmentConfirmation, PollInvitation}

  @line "Received this email unexpectedly?"

  defp booked(username) do
    %{user: user} = create_user_with_profile(%{username: username})
    meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})
    {meeting, AppointmentBuilder.from_meeting(meeting)}
  end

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
      assert ReportLine.for_host(-1, poll: "t") == nil
    end

    test "names the host's page and the poll while reports are on" do
      with_scoped_config(:tymeslot, :abuse_reports_enabled, true)
      %{user: user} = create_user_with_profile(%{username: "poll-host"})

      assert ReportLine.for_host(user.id, poll: "tok") =~ ~r{/report/poll-host\?poll=tok$}
      assert ReportLine.for_host(nil, poll: "tok") == nil
    end
  end

  describe "meeting emails" do
    test "the attendee's confirmation carries the line naming the meeting" do
      with_scoped_config(:tymeslot, :abuse_reports_enabled, true)
      {meeting, details} = booked("line-host")

      assert details.abuse_report_url =~ ~r{/report/line-host\?meeting=#{meeting.uid}$}

      email = AppointmentConfirmation.render(:attendee, "booker@example.com", details)

      assert email.html_body =~ @line
      assert email.html_body =~ "/report/line-host?meeting=#{meeting.uid}"
      assert email.text_body =~ "#{@line} Report it: #{details.abuse_report_url}"
    end

    test "the host's own confirmation carries no line" do
      with_scoped_config(:tymeslot, :abuse_reports_enabled, true)
      {_meeting, details} = booked("own-copy-host")

      email = AppointmentConfirmation.render(:organizer, "host@example.com", details)

      refute email.html_body =~ @line
      refute email.text_body =~ @line
    end

    test "no email carries the line while reports are off" do
      {_meeting, details} = booked("quiet-host")

      assert details.abuse_report_url == nil

      email = AppointmentConfirmation.render(:attendee, "booker@example.com", details)

      refute email.html_body =~ @line
      refute email.text_body =~ @line
    end
  end

  test "a poll invitation carries the line naming the poll" do
    with_scoped_config(:tymeslot, :abuse_reports_enabled, true)
    %{user: user} = create_user_with_profile(%{username: "inviting-host"})
    poll = insert(:poll, user: user)
    insert(:poll_time_slot, poll: poll)
    invitee = insert(:poll_participant, poll: poll, email: "invitee@example.com", locale: "en")

    email =
      PollInvitation.render(Repo.preload(poll, :time_slots), invitee, "https://example.com/v")

    assert email.html_body =~ "/report/inviting-host?poll=#{poll.token}"
    assert email.text_body =~ "/report/inviting-host?poll=#{poll.token}"
  end
end
