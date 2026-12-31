defmodule Tymeslot.Emails.Templates.BookingApprovalEmailsTest do
  @moduledoc """
  The two emails a held booking produces.

  Rendering is itself the load-bearing assertion: `MjmlEmail.compile_mjml/1`
  raises on malformed markup, so a template that builds at all has produced
  valid MJML. The rest pins the wording that has to be right — that the
  invitee is not told the meeting is confirmed, and that no calendar file
  goes out promising a time nobody has agreed to.
  """

  use ExUnit.Case, async: true

  @moduletag :emails
  @moduletag :bookings

  alias Ecto.UUID
  alias Tymeslot.Emails.Templates.BookingApprovalRequest
  alias Tymeslot.Emails.Templates.BookingRequestOutcome
  alias Tymeslot.Emails.Templates.BookingRequestReceived
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting

  @urls %{
    review_url: "https://example.com/meeting-request/tok",
    approve_url: "https://example.com/meeting-request/tok?intent=approve",
    decline_url: "https://example.com/meeting-request/tok?intent=decline"
  }

  defp meeting(attrs \\ %{}) do
    base = %Meeting{
      id: UUID.generate(),
      uid: "booking-capability-uid",
      calendar_uid: "abc-123",
      title: "Strategy call",
      meeting_type: "Strategy call",
      start_time: ~U[2026-09-01 13:00:00Z],
      end_time: ~U[2026-09-01 13:30:00Z],
      duration: 30,
      location: "Video Call",
      organizer_name: "Sam Host",
      organizer_email: "sam@example.com",
      attendee_name: "Alex Guest",
      attendee_email: "alex@example.com",
      attendee_message: "Hoping to talk about Q4.",
      attendee_timezone: "Europe/Ljubljana",
      attendee_locale: "en",
      cancel_url: "https://example.com/sam/meeting/abc-123/cancel",
      approval_deadline_at: ~U[2026-08-30 09:00:00Z],
      status: :awaiting_approval
    }

    struct!(base, attrs)
  end

  defp calendar_attachment?(attachment) do
    String.ends_with?(attachment.filename || "", ".ics") or
      String.contains?(attachment.content_type || "", "calendar")
  end

  describe "BookingRequestReceived" do
    test "addresses the invitee and never claims the meeting is confirmed" do
      email = BookingRequestReceived.render(meeting())

      assert email.to == [{"Alex Guest", "alex@example.com"}]
      assert email.subject =~ "Request received"
      refute email.subject =~ "Confirmed"

      assert email.html_body =~ "Request received"
      refute email.html_body =~ "is all set"
    end

    test "carries no calendar attachment" do
      # An .ics would put the meeting on the invitee's calendar as though the
      # host had agreed to it, and they would then ignore the real
      # confirmation when it arrives. The inline brand logo is expected and
      # is not a calendar file.
      calendar_parts =
        meeting()
        |> BookingRequestReceived.render()
        |> Map.fetch!(:attachments)
        |> Enum.filter(&calendar_attachment?/1)

      assert calendar_parts == []
    end

    test "names the deadline the invitee is waiting on" do
      html = BookingRequestReceived.render(meeting()).html_body

      assert html =~ "will reply by"
    end

    test "falls back to a vaguer promise when no deadline was recorded" do
      html = BookingRequestReceived.render(meeting(%{approval_deadline_at: nil})).html_body

      assert html =~ "get back to you shortly"
      refute html =~ "will reply by"
    end

    test "offers withdrawal only when there is a cancel link" do
      assert BookingRequestReceived.render(meeting()).html_body =~ "withdraw your request"

      # The link is built from the booking's uid, so only a meeting without
      # one has nothing to withdraw through.
      refute BookingRequestReceived.render(meeting(%{uid: nil, cancel_url: nil})).html_body =~
               "withdraw your request"
    end

    test "links the withdrawal to the booking's current cancel page, not the stored copy" do
      html = BookingRequestReceived.render(meeting()).html_body

      assert html =~ "/meeting/booking-capability-uid/cancel"
      refute html =~ "https://example.com/sam/meeting/abc-123/cancel"
    end
  end

  describe "BookingApprovalRequest" do
    test "addresses the host and offers both answers" do
      email = BookingApprovalRequest.render(:request, meeting(), @urls, "en")

      assert email.to == [{"Sam Host", "sam@example.com"}]
      assert email.subject =~ "Booking request"
      assert email.html_body =~ @urls.approve_url
      assert email.html_body =~ @urls.decline_url
    end

    test "names the invitee's zone alongside their time" do
      html = BookingApprovalRequest.render(:request, meeting(), @urls, "en").html_body

      assert html =~ "(Europe/Ljubljana)"
    end

    test "does not label a UTC time with an invitee zone that no longer resolves" do
      meeting = meeting(%{attendee_timezone: "Mars/Olympus_Mons"})
      email = BookingApprovalRequest.render(:request, meeting, @urls, "en")

      assert email.html_body =~ "For Alex Guest, that"
      refute email.html_body =~ "Mars/Olympus_Mons"
      refute email.text_body =~ "Mars/Olympus_Mons"
    end

    test "shows the host what the invitee said" do
      html = BookingApprovalRequest.render(:request, meeting(), @urls, "en").html_body

      assert html =~ "Hoping to talk about Q4."
      assert html =~ "alex@example.com"
    end

    test "states that following a link decides nothing on its own" do
      # The security model depends on the host understanding the buttons open
      # a page rather than acting, so it has to be said in the email.
      html = BookingApprovalRequest.render(:request, meeting(), @urls, "en").html_body

      assert html =~ "Nothing is decided until you choose there."
    end

    test "warns what happens if the host does not answer" do
      html = BookingApprovalRequest.render(:request, meeting(), @urls, "en").html_body

      assert html =~ "the request lapses"
    end

    test "the nudge variant reframes the same request as a reminder" do
      request = BookingApprovalRequest.render(:request, meeting(), @urls, "en")
      nudge = BookingApprovalRequest.render(:nudge, meeting(), @urls, "en")

      assert nudge.subject =~ "Reminder"
      refute request.subject =~ "Reminder"

      assert nudge.html_body =~ "still waiting"
      assert nudge.html_body =~ @urls.approve_url
    end

    test "renders for a host with no message from the invitee" do
      email =
        BookingApprovalRequest.render(:request, meeting(%{attendee_message: nil}), @urls, "en")

      assert email.html_body =~ @urls.approve_url
    end
  end

  describe "a request raised by rescheduling a confirmed booking" do
    # `first_announced_at` is what says the booking was confirmed and
    # announced before the reschedule sent it back into the gate.
    defp moved_meeting, do: meeting(%{first_announced_at: ~U[2026-08-20 10:00:00Z]})

    @previous ~U[2026-08-28 08:00:00Z]

    test "the host is asked about moving a booking, not about a new one" do
      email =
        BookingApprovalRequest.render(:request, moved_meeting(), @urls, "en",
          previous_start_time: @previous
        )

      assert email.subject =~ "Reschedule request"
      refute email.subject =~ "Booking request"
      assert email.html_body =~ "would like to move their confirmed booking"
      assert email.html_body =~ "Requested New Time"
      assert email.html_body =~ "Previously scheduled for"
      assert email.text_body =~ "Previously scheduled for"
      assert email.html_body =~ @urls.approve_url
    end

    test "the host's nudge keeps the reschedule framing" do
      nudge = BookingApprovalRequest.render(:nudge, moved_meeting(), @urls, "en")

      assert nudge.subject =~ "Reminder"
      assert nudge.subject =~ "reschedule request"
      assert nudge.html_body =~ "Reschedule request still waiting"
    end

    test "the invitee is told their change is pending, not that a booking was made" do
      email = BookingRequestReceived.render(moved_meeting(), previous_start_time: @previous)

      assert email.subject =~ "Reschedule requested"
      assert email.html_body =~ "Reschedule Request Received"
      assert email.html_body =~ "the new time isn&#39;t final yet"
      assert email.html_body =~ "Previously scheduled for"
      assert email.text_body =~ "Previously scheduled for"
    end

    test "without the previous time the wording still reads as a reschedule" do
      # The nudge and a retried job may not know the old time; the email must
      # still say what it is about rather than invent or drop the context.
      email = BookingRequestReceived.render(moved_meeting())

      assert email.subject =~ "Reschedule requested"
      refute email.html_body =~ "Previously scheduled for"
    end

    test "a first-time request keeps the booking wording" do
      assert BookingRequestReceived.render(meeting(), previous_start_time: @previous).subject =~
               "Request received"

      host = BookingApprovalRequest.render(:request, meeting(), @urls, "en")
      assert host.subject =~ "Booking request"
      refute host.html_body =~ "Previously scheduled for"
    end
  end

  describe "BookingRequestOutcome" do
    test "a decline quotes the host's reason back" do
      email =
        BookingRequestOutcome.render(:declined, meeting(%{decline_reason: "Away that week"}))

      assert email.to == [{"Alex Guest", "alex@example.com"}]
      assert email.subject =~ "Request declined"
      assert email.html_body =~ "Away that week"
      assert email.text_body =~ "Away that week"
    end

    test "a decline with no reason invents none" do
      email = BookingRequestOutcome.render(:declined, meeting(%{decline_reason: nil}))

      # Substring without the apostrophe: the sentence is HTML-escaped as a
      # whole (it also carries the organiser's name), so a plain `'` in the
      # static copy renders as `&#39;` in the markup even though it displays
      # correctly.
      assert email.html_body =~ "able to take this booking"
      refute email.html_body =~ "They added:"
      refute email.text_body =~ "They added:"
    end

    test "an expiry does not tell the invitee the host refused" do
      email = BookingRequestOutcome.render(:expired, meeting())

      assert email.subject =~ "Request expired"
      assert email.html_body =~ "get to your request in time"
      refute email.html_body =~ "able to take this booking"
      refute email.text_body =~ "able to take this booking"
    end

    test "the two variants do not share a subject line" do
      declined = BookingRequestOutcome.render(:declined, meeting()).subject
      expired = BookingRequestOutcome.render(:expired, meeting()).subject

      assert declined != expired
    end

    test "an expired request never quotes a stale decline reason" do
      # `decline_reason` is only ever written by a decline, but a meeting
      # reaching expiry after an earlier gate cycle could still carry one, and
      # attributing it to a host who simply did not answer would be a lie.
      email =
        BookingRequestOutcome.render(:expired, meeting(%{decline_reason: "Away that week"}))

      refute email.html_body =~ "Away that week"
    end

    test "carries no calendar attachment either" do
      calendar_parts =
        :declined
        |> BookingRequestOutcome.render(meeting())
        |> Map.fetch!(:attachments)
        |> Enum.filter(&calendar_attachment?/1)

      assert calendar_parts == []
    end

    test "an empty decline reason does not print a dangling label" do
      # `Approval.normalise_reason/1` maps `""` to `nil` upstream, but the
      # template must not depend on that being the only writer of the field.
      email = BookingRequestOutcome.render(:declined, meeting(%{decline_reason: ""}))

      refute email.html_body =~ "They added:"
      refute email.text_body =~ "They added:"
    end

    test "preserves newlines a host typed into a decline reason" do
      email =
        BookingRequestOutcome.render(:declined, meeting(%{decline_reason: "Line one\nLine two"}))

      # mrml re-serialises the self-closing tag as `<br />`.
      assert email.html_body =~ "Line one<br />Line two"
      assert email.text_body =~ "Line one\nLine two"
    end
  end

  describe "BookingRequestOutcome for a rescheduled booking" do
    # A booking confirmed before (`first_announced_at`) that a reschedule sent
    # back into the gate: releasing it cancels the booking itself.
    defp released_booking(attrs \\ %{}) do
      meeting(Map.merge(%{first_announced_at: ~U[2026-08-20 10:00:00Z], ical_sequence: 2}, attrs))
    end

    defp calendar_file(email) do
      Enum.find(email.attachments, &calendar_attachment?/1)
    end

    test "a decline says the booking is cancelled, not just that a time was refused" do
      email = BookingRequestOutcome.render(:declined, released_booking())

      assert email.subject =~ "Reschedule declined, booking cancelled"
      assert email.html_body =~ "Reschedule Declined"
      assert email.html_body =~ "your booking has been cancelled"
      assert email.text_body =~ "your booking has been cancelled"
    end

    test "an expiry says the same without claiming the host refused" do
      email = BookingRequestOutcome.render(:expired, released_booking())

      assert email.subject =~ "Reschedule request expired, booking cancelled"
      refute email.subject =~ "declined"
      assert email.html_body =~ "didn&#39;t get to your reschedule request in time"
    end

    test "removes the booking from the invitee's calendar" do
      # The original confirmation put the booking in the invitee's calendar
      # under its UID; without a cancellation for that UID it would stay there.
      for variant <- [:declined, :expired] do
        ics = variant |> BookingRequestOutcome.render(released_booking()) |> calendar_file()

        assert ics, "expected a calendar file for #{variant}"
        assert ics.data =~ "STATUS:CANCELLED"
        assert ics.data =~ "UID:abc-123@"
        refute ics.data =~ "booking-capability-uid"
        assert ics.filename == "appointment-abc-123.ics"
        assert ics.data =~ "SEQUENCE:3"
        refute ics.data =~ "METHOD:CANCEL"
      end
    end

    test "still quotes the host's reason for declining" do
      email =
        BookingRequestOutcome.render(
          :declined,
          released_booking(%{decline_reason: "Fully booked"})
        )

      assert email.html_body =~ "Fully booked"
      assert email.text_body =~ "Fully booked"
    end

    test "a first-time request keeps its wording and sends no calendar file" do
      email = BookingRequestOutcome.render(:declined, meeting())

      assert email.subject =~ "Request declined"
      refute email.subject =~ "cancelled"
      refute calendar_file(email)
    end
  end

  # The stored title is the organiser's calendar event title, in their
  # language. The invitee reads it in theirs.
  describe "the booking's title in the invitee's language" do
    defp german_hosted(attrs) do
      meeting(Map.merge(%{title: "Strategy call mit Alex Guest", attendee_locale: "fr"}, attrs))
    end

    test "the acknowledgement's subject names the booking in the invitee's language" do
      email = BookingRequestReceived.render(german_hosted(%{}))

      assert email.subject =~ "Strategy call avec Alex Guest"
      refute email.subject =~ "mit"
    end

    test "the outcome's subject names the booking in the invitee's language" do
      email = BookingRequestOutcome.render(:declined, german_hosted(%{}))

      assert email.subject =~ "Strategy call avec Alex Guest"
    end

    test "the calendar cancellation carries the title in the language it is tagged with" do
      email =
        BookingRequestOutcome.render(
          :expired,
          german_hosted(%{first_announced_at: ~U[2026-08-20 10:00:00Z], ical_sequence: 2})
        )

      ics = Enum.find(email.attachments, &calendar_attachment?/1)

      assert ics.data =~ "SUMMARY;LANGUAGE=fr:Strategy call avec Alex Guest"
    end

    test "a title the organiser wrote is not rebuilt" do
      email = BookingRequestReceived.render(german_hosted(%{title: "Q4 planning"}))

      assert email.subject =~ "Q4 planning"
    end
  end

  describe "held-request location classification" do
    test "a held video request shows Video Call rather than TBD" do
      # `location` and `meeting_url` are both nil on a held request — the
      # video room isn't created until the host approves — so the honest
      # signal that this is a video meeting is `video_integration_id`, set at
      # booking time.
      html =
        meeting(%{location: nil, meeting_url: nil, video_integration_id: 42})
        |> BookingRequestReceived.render()
        |> Map.fetch!(:html_body)

      assert html =~ "Video Call"
      refute html =~ "TBD"
    end
  end

  describe "escaping of user-controlled text spliced into HTML" do
    @malicious "<script>alert(1)</script> & \"quoted\" 'single'"
    @escaped "&lt;script&gt;alert(1)&lt;/script&gt;"

    test "BookingApprovalRequest escapes the attendee name" do
      html =
        BookingApprovalRequest.render(
          :request,
          meeting(%{attendee_name: @malicious}),
          @urls,
          "en"
        ).html_body

      refute html =~ "<script>alert(1)</script>"
      assert html =~ @escaped
    end

    test "BookingRequestReceived escapes the organizer name" do
      html = BookingRequestReceived.render(meeting(%{organizer_name: @malicious})).html_body

      refute html =~ "<script>alert(1)</script>"
      assert html =~ @escaped
    end

    test "BookingRequestOutcome escapes the organizer name" do
      email =
        BookingRequestOutcome.render(:declined, meeting(%{organizer_name: @malicious}))

      refute email.html_body =~ "<script>alert(1)</script>"
      assert email.html_body =~ @escaped
    end

    test "BookingRequestOutcome escapes a host-typed decline reason quoted back to the invitee" do
      email =
        BookingRequestOutcome.render(:declined, meeting(%{decline_reason: @malicious}))

      refute email.html_body =~ "<script>alert(1)</script>"
      assert email.html_body =~ @escaped
    end

    test "BookingRequestReceived leaves out a withdraw link whose href is not safe" do
      email =
        BookingRequestReceived.render(meeting(%{uid: nil, cancel_url: "javascript:alert(1)"}))

      refute email.html_body =~ "withdraw your request"
      refute email.html_body =~ "javascript:alert(1)"
      refute email.html_body =~ ~s(href="#")
      refute email.text_body =~ "javascript:alert(1)"
    end
  end

  describe "an in-person meeting whose address is arranged after booking" do
    @note "The address will be arranged with you after booking."
    @host_note "The address is to be arranged with the booker."

    defp to_arrange,
      do: meeting(%{location_kind: :in_person, address_to_arrange: true, location: "In person"})

    test "each email to the booker notes it under the location, in HTML and text" do
      for email <- [
            BookingRequestReceived.render(to_arrange()),
            BookingRequestOutcome.render(:declined, to_arrange())
          ] do
        assert email.html_body =~ @note
        assert email.text_body =~ "Location: In person\n#{@note}"
        refute email.html_body =~ @host_note
        refute email.text_body =~ @host_note
      end
    end

    test "the approval request tells the host to arrange it with the booker" do
      email = BookingApprovalRequest.render(:request, to_arrange(), @urls, "en")

      assert email.html_body =~ @host_note
      assert email.text_body =~ "Location: In person\n#{@host_note}"
      refute email.html_body =~ @note
      refute email.text_body =~ @note
    end

    test "a meeting at a saved venue carries no note" do
      at_venue = meeting(%{location_kind: :in_person, venue_id: 7, location: "Office"})

      refute BookingRequestReceived.render(at_venue).text_body =~ @note
    end
  end

  describe "Reply-To" do
    # Sent from the instance's own address, so a reply would otherwise land
    # in a mailbox nobody reads.
    test "the invitee's request receipt replies to the host" do
      email = BookingRequestReceived.render(meeting())

      assert email.reply_to == {"Sam Host", "sam@example.com"}
      assert {"Sam Host", instance_address()} == email.from
    end

    test "the invitee's outcome notice replies to the host" do
      email = BookingRequestOutcome.render(:declined, meeting())

      assert email.reply_to == {"Sam Host", "sam@example.com"}
      assert {"Sam Host", instance_address()} == email.from
    end

    test "the host's approval request replies to the invitee" do
      email = BookingApprovalRequest.render(:request, meeting(), @urls, "en")

      assert email.reply_to == {"Alex Guest", "alex@example.com"}
      assert {_name, address} = email.from
      assert address == instance_address()
    end

    defp instance_address, do: Application.get_env(:tymeslot, :email)[:from_email]
  end
end
