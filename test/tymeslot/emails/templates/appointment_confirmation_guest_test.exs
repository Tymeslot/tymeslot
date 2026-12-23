defmodule Tymeslot.Emails.Templates.AppointmentConfirmationGuestTest do
  @moduledoc """
  Guest-side render tests for `AppointmentConfirmation`: recipient, subject
  line, RSVP action links, and the video join section.
  """

  use Tymeslot.DataCase, async: true
  @moduletag :emails

  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.Templates.AppointmentConfirmation
  import Tymeslot.EmailTestHelpers

  defp guest_details(overrides \\ %{}) do
    build_appointment_details(
      Map.merge(
        %{
          guest_name: "Greg Guest",
          guest_accept_url: "https://tymeslot.example.com/guest/accept/tok",
          guest_decline_url: "https://tymeslot.example.com/guest/decline/tok"
        },
        overrides
      )
    )
  end

  describe "render/3 as guest" do
    test "sets recipient from the guest name and email" do
      email = AppointmentConfirmation.render(:guest, "greg@example.com", guest_details())

      assert email.to == [{"Greg Guest", "greg@example.com"}]
    end

    test "falls back to the email address when the guest has no name" do
      email =
        AppointmentConfirmation.render(
          :guest,
          "greg@example.com",
          guest_details(%{guest_name: nil})
        )

      assert email.to == [{"greg@example.com", "greg@example.com"}]
    end

    test "subject announces the invitation" do
      details = guest_details()
      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert email.subject =~ "invited"
      assert email.subject =~ details.organizer_name
    end

    # The links are under the booker's uid, which lets its holder cancel the
    # booking; a guest is never handed it.
    test "never carries the booker's calendar links" do
      details =
        guest_details(%{
          calendar_ics_url: "https://tymeslot.example.com/host/meeting/booker-uid/calendar.ics",
          google_calendar_url:
            "https://tymeslot.example.com/host/meeting/booker-uid/google-calendar"
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      refute email.html_body =~ "booker-uid"
      refute email.text_body =~ "booker-uid"
    end

    test "includes the guest's own calendar links in both bodies" do
      details =
        guest_details(%{
          guest_calendar_ics_url: "https://tymeslot.example.com/guest/tok/calendar.ics",
          guest_google_calendar_url: "https://tymeslot.example.com/guest/tok/google-calendar"
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert email.html_body =~ "Add it to your calendar"
      assert email.text_body =~ "ADD IT TO YOUR CALENDAR:"

      for body <- [email.html_body, email.text_body] do
        assert body =~ details.guest_calendar_ics_url
        assert body =~ details.guest_google_calendar_url
      end
    end

    test "includes the RSVP links in both bodies" do
      email = AppointmentConfirmation.render(:guest, "greg@example.com", guest_details())

      assert email.html_body =~ "https://tymeslot.example.com/guest/accept/tok"
      assert email.html_body =~ "https://tymeslot.example.com/guest/decline/tok"
      assert email.text_body =~ "https://tymeslot.example.com/guest/accept/tok"
      assert email.text_body =~ "https://tymeslot.example.com/guest/decline/tok"
    end

    # Regression: the guest variant rendered no join link in either body, so a
    # guest invited to a video meeting could RSVP but had no way to attend.
    test "includes the video join link in both bodies" do
      details =
        guest_details(%{
          meeting_url: "https://meet.example.com/room-123",
          location_type: :video
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert email.html_body =~ "https://meet.example.com/room-123"
      assert email.html_body =~ "Join when you&#39;re ready"
      assert email.html_body =~ "Join Meeting"
      assert email.text_body =~ "https://meet.example.com/room-123"
      assert email.text_body =~ "JOIN VIDEO MEETING"
    end

    # The participant URL is minted with the booker's name and email baked in;
    # it identifies that one person, so a third-party guest must not be handed
    # it. Guests get an identity-free link instead, and where the payload
    # carries none they fall back to the room URL, matching the ICS attachment
    # this same email already carries.
    test "join link uses the room URL, not the booker's or host's personal URL" do
      details =
        guest_details(%{
          meeting_url: "https://meet.example.com/PLAIN-ROOM",
          organizer_video_url: "https://meet.example.com/HOST-TOKEN",
          attendee_video_url: "https://meet.example.com/PARTICIPANT-TOKEN"
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert email.html_body =~ "PLAIN-ROOM"
      assert email.text_body =~ "PLAIN-ROOM"
      refute email.html_body =~ "HOST-TOKEN"
      refute email.text_body =~ "HOST-TOKEN"
      refute email.html_body =~ "PARTICIPANT-TOKEN"
      refute email.text_body =~ "PARTICIPANT-TOKEN"
    end

    # On a Jitsi server enforcing token authentication the bare room URL opens
    # nothing, so the payload carries a link of the guests' own: room-scoped,
    # naming nobody and not a moderator. It is preferred over the room URL
    # wherever it is present.
    test "join link prefers the guests' own link over the bare room URL" do
      details =
        guest_details(%{
          meeting_url: "https://meet.example.com/PLAIN-ROOM",
          guest_video_url: "https://meet.example.com/PLAIN-ROOM?jwt=GUEST-TOKEN",
          organizer_video_url: "https://meet.example.com/HOST-TOKEN",
          attendee_video_url: "https://meet.example.com/PARTICIPANT-TOKEN"
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert email.html_body =~ "jwt=GUEST-TOKEN"
      assert email.text_body =~ "jwt=GUEST-TOKEN"
      refute email.html_body =~ "HOST-TOKEN"
      refute email.text_body =~ "PARTICIPANT-TOKEN"
    end

    test "no join section is rendered for a non-video meeting" do
      details =
        guest_details(%{
          meeting_url: nil,
          organizer_video_url: nil,
          attendee_video_url: nil,
          location: "Conference Room A"
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      refute email.html_body =~ "Join Meeting"
      refute email.text_body =~ "JOIN VIDEO MEETING"
    end

    test "includes an ICS calendar attachment" do
      details = guest_details()
      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert %Swoosh.Attachment{filename: filename} =
               Enum.find(email.attachments, &(&1.content_type =~ "text/calendar"))

      assert filename =~ details.uid
      assert filename =~ ".ics"
    end

    # The invitation lands in the guest's calendar, and that entry is where
    # they are most likely to click from when the meeting starts.
    test "the calendar attachment carries the guests' own link, not the bare room URL" do
      details =
        guest_details(%{
          meeting_url: "https://meet.example.com/PLAIN-ROOM",
          guest_video_url: "https://meet.example.com/PLAIN-ROOM?jwt=GUEST-TOKEN"
        })

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      assert %Swoosh.Attachment{data: ics} =
               Enum.find(email.attachments, &(&1.content_type =~ "text/calendar"))

      # RFC 5545 folds content lines at 75 octets, so the fold is undone
      # before matching rather than hoping the link lands inside one.
      assert String.replace(ics, "\r\n ", "") =~ "jwt=GUEST-TOKEN"
    end

    test "subject is free of CR/LF when the organiser name carries a header payload" do
      details = guest_details(%{organizer_name: "John\r\nCc: someone@evil.com"})

      email = AppointmentConfirmation.render(:guest, "greg@example.com", details)

      email = Delivery.sanitise_headers(email)
      refute email.subject =~ "\r"
      refute email.subject =~ "\n"
    end
  end

  describe "render/3 as guest, naming who invited them" do
    defp named(overrides),
      do:
        guest_details(
          Map.merge(%{attendee_name: "Bella Booker", organizer_name: "Olive Host"}, overrides)
        )

    test "names the booker for a guest brought on the booking page" do
      email =
        AppointmentConfirmation.render(
          :guest,
          "greg@example.com",
          named(%{guest_invited_by: :booker})
        )

      for body <- [email.html_body, email.text_body] do
        assert body =~ "Bella Booker has invited you as a guest to this meeting with Olive Host."
      end
    end

    # A guest the host added (the Add Guests dialog, a Quick Add meeting, a
    # confirmed poll) was not invited by the person the meeting is with.
    test "names the host for a guest the host added" do
      email =
        AppointmentConfirmation.render(
          :guest,
          "greg@example.com",
          named(%{guest_invited_by: :organizer})
        )

      for body <- [email.html_body, email.text_body] do
        assert body =~ "Olive Host has invited you as a guest to this meeting."
        refute body =~ "Bella Booker has invited you"
      end
    end

    test "names the booker when the payload does not say who invited the guest" do
      email = AppointmentConfirmation.render(:guest, "greg@example.com", named(%{}))

      assert email.text_body =~ "Bella Booker has invited you as a guest"
    end
  end
end
