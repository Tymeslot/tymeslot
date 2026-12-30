defmodule Tymeslot.Emails.EmailServiceTest do
  use Tymeslot.DataCase, async: true
  @moduletag :emails

  import Tymeslot.EmailTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.DirectEmailSends

  alias Tymeslot.Emails.EmailService

  alias Tymeslot.Emails.Templates.{
    AppointmentCancellation,
    AppointmentConfirmation,
    AppointmentReminder
  }

  # Exercises sends directly rather than through the job that makes them.
  setup :allow_direct_sends

  # Returns the next delivered email, failing the test if none was delivered.
  # These tests care about *which* message went to *whom*, so they read the
  # mailbox in order rather than searching it.
  defp next_email do
    assert_received {:email, email}
    email
  end

  defp assert_no_more_emails do
    refute_received {:email, _email}
  end

  describe "send_appointment_confirmation_to_organizer/2 and send_appointment_confirmation_to_attendee/2" do
    test "sends the organizer variant to the organizer and the attendee variant to the attendee" do
      details = build_appointment_details()

      assert {:ok, _response} =
               EmailService.send_appointment_confirmation_to_organizer(
                 details.organizer_email,
                 details
               )

      assert {:ok, _response} =
               EmailService.send_appointment_confirmation_to_attendee(
                 details.attendee_email,
                 details
               )

      organizer = next_email()
      assert organizer.to == [{"John Organizer", "organizer@example.com"}]
      assert organizer.subject == "New Appointment: Jane Attendee - 15 Jan"

      attendee = next_email()
      assert attendee.to == [{"Jane Attendee", "attendee@example.com"}]
      assert attendee.subject == "Appointment Confirmed - 15 Jan with John Organizer"

      assert_no_more_emails()
    end
  end

  describe "send_appointment_reminder_to_organizer/2 and send_appointment_reminder_to_attendee/2" do
    test "a custom time_until reaches both subjects" do
      details =
        build_appointment_details(%{
          time_until: "1 hour",
          time_until_friendly: "in 1 hour",
          reminder_raw: %{value: 1, unit: "hours"}
        })

      assert {:ok, _response} =
               EmailService.send_appointment_reminder_to_organizer(
                 details.organizer_email,
                 details
               )

      assert {:ok, _response} =
               EmailService.send_appointment_reminder_to_attendee(
                 details.attendee_email,
                 details
               )

      assert next_email().subject =~ "in 1 hour"
      assert next_email().subject =~ "1 hour"
      assert_no_more_emails()
    end
  end

  describe "send_cancellation_email_to_organizer/2 and send_cancellation_email_to_attendee/2" do
    test "tells each party the meeting is cancelled, naming the other one" do
      details = build_appointment_details()

      assert {:ok, _response} =
               EmailService.send_cancellation_email_to_organizer(details.organizer_email, details)

      assert {:ok, _response} =
               EmailService.send_cancellation_email_to_attendee(details.attendee_email, details)

      organizer = next_email()
      assert organizer.to == [{"John Organizer", "organizer@example.com"}]
      assert organizer.subject == "Meeting Cancelled - 15 Jan with Jane Attendee"

      attendee = next_email()
      assert attendee.to == [{"Jane Attendee", "attendee@example.com"}]
      assert attendee.subject == "Meeting Cancelled - 15 Jan with John Organizer"

      assert_no_more_emails()
    end
  end

  describe "send_email_verification/2" do
    test "sends the verification link to the user's address" do
      user = build_user_data(%{email: "user@example.com", name: "Test User"})
      verification_url = "https://example.com/verify/token123"

      assert {:ok, _response} = EmailService.send_email_verification(user, verification_url)

      email = next_email()
      assert email.to == [{"Test User", "user@example.com"}]
      assert email.subject == "Verify your email address"
      assert email.html_body =~ verification_url
      assert email.text_body =~ verification_url
    end
  end

  describe "send_password_reset/2" do
    test "sends the reset link to the user's address" do
      user = build_user_data(%{email: "reset@example.com"})
      reset_url = "https://example.com/reset/token456"

      assert {:ok, _response} = EmailService.send_password_reset(user, reset_url)

      email = next_email()
      assert email.to == [{"Test User", "reset@example.com"}]
      assert email.subject == "Reset your password"
      assert email.html_body =~ reset_url
      assert email.text_body =~ reset_url
    end
  end

  describe "send_no_password_to_reset/3" do
    test "tells a social account which provider it signs in with, and links to sign in" do
      user = build_user_data(%{email: "social@example.com"})
      sign_in_url = "https://example.com/auth/login"

      assert {:ok, _response} =
               EmailService.send_no_password_to_reset(user, "github", sign_in_url)

      email = next_email()
      assert email.to == [{"Test User", "social@example.com"}]
      assert email.subject == "Your Tymeslot account has no password"
      assert email.text_body =~ "signs in with GitHub, so it has no password to reset"
      assert email.html_body =~ sign_in_url
      assert email.text_body =~ sign_in_url
      assert_no_more_emails()
    end
  end

  describe "send_signup_attempt_notice/3" do
    test "tells the owner someone tried to sign up, with sign-in and reset links" do
      user = build_user_data(%{email: "owner@example.com"})
      sign_in_url = "https://example.com/auth/login"
      reset_url = "https://example.com/auth/reset-password"

      assert {:ok, _response} =
               EmailService.send_signup_attempt_notice(user, sign_in_url, reset_url)

      email = next_email()
      assert email.to == [{"Test User", "owner@example.com"}]
      assert email.subject == "You already have a Tymeslot account"
      assert email.text_body =~ "tried to create a new Tymeslot account with this email address"
      assert email.html_body =~ ~s(href="#{sign_in_url}")
      assert email.html_body =~ ~s(href="#{reset_url}")
      assert email.text_body =~ reset_url
      assert_no_more_emails()
    end
  end

  describe "send_social_signup_confirmation/3" do
    test "sends the finish-signing-up link to the typed address" do
      recipient = %{email: "typed@example.com", name: "Ada", locale: "en"}
      url = "https://example.com/auth/oauth/confirm/token"

      assert {:ok, _response} =
               EmailService.send_social_signup_confirmation(recipient, "github", url)

      email = next_email()
      assert email.to == [{"Ada", "typed@example.com"}]
      assert email.subject == "Confirm your email to finish signing up"
      assert email.html_body =~ url
      assert_no_more_emails()
    end
  end

  describe "send_email_change_verification/3" do
    test "sends the verification to the new address, never the current one" do
      user = build_user_data(%{email: "old@example.com"})
      verification_url = "https://example.com/verify-change/token"

      assert {:ok, _response} =
               EmailService.send_email_change_verification(
                 user,
                 "new@example.com",
                 verification_url
               )

      email = next_email()
      assert email.to == [{"Test User", "new@example.com"}]
      assert email.subject == "Verify your new email address"
      assert email.html_body =~ verification_url
      assert_no_more_emails()
    end
  end

  describe "send_email_change_notification/3" do
    test "warns the old address that a change was requested" do
      user = build_user_data(%{email: "old@example.com"})

      assert {:ok, _response} =
               EmailService.send_email_change_notification(
                 user,
                 "new@example.com",
                 ~U[2026-03-14 12:00:00Z]
               )

      email = next_email()
      assert email.to == [{"Test User", "old@example.com"}]
      assert email.subject =~ "Email Change Request"
      assert_no_more_emails()
    end
  end

  describe "send_email_change_confirmation/5" do
    test "confirms to the address named" do
      user = build_user_data()

      for role <- [:old, :new] do
        assert {:ok, _response} =
                 EmailService.send_email_change_confirmation(
                   role,
                   user,
                   "old@example.com",
                   "new@example.com",
                   ~U[2026-03-14 12:00:00Z]
                 )
      end

      old = next_email()
      assert old.to == [{"Test User", "old@example.com"}]
      assert old.subject == "Email Address Changed - Tymeslot Account"

      new = next_email()
      assert new.to == [{"Test User", "new@example.com"}]
      assert new.subject == "Email Address Changed Successfully"

      assert_no_more_emails()
    end
  end

  describe "send_calendar_invitation/2" do
    test "sends the invitation to the address given, not to a detail field" do
      details = build_invitation_details()

      assert {:ok, _response} =
               EmailService.send_calendar_invitation("attendee@example.com", details)

      email = next_email()
      assert email.to == [{"", "attendee@example.com"}]
      assert email.subject =~ "Calendar Invitation - Test Event"
      assert_no_more_emails()
    end

    test "carries the custom title and location through, with an .ics attached" do
      details =
        build_invitation_details(%{
          event_title: "Team Standup",
          location: "Conference Room B",
          description: "Weekly sync"
        })

      assert {:ok, _response} =
               EmailService.send_calendar_invitation("colleague@example.com", details)

      email = next_email()
      assert email.to == [{"", "colleague@example.com"}]
      assert email.subject =~ "Team Standup"
      assert email.html_body =~ "Conference Room B"
      assert email.text_body =~ "Conference Room B"

      # The description reaches the guest through the calendar file, not the body.
      assert Enum.any?(email.attachments, &String.ends_with?(&1.filename, ".ics"))
    end
  end

  describe "template integration" do
    test "organizer confirmation template creates a valid Swoosh email" do
      details = build_appointment_details()

      org_email =
        AppointmentConfirmation.render(:organizer, details.organizer_email, details)

      assert %Swoosh.Email{} = org_email
      assert org_email.to == [{"John Organizer", "organizer@example.com"}]
      assert org_email.subject == "New Appointment: Jane Attendee - 15 Jan"
    end

    test "attendee confirmation template creates a valid Swoosh email" do
      details = build_appointment_details()

      att_email =
        AppointmentConfirmation.render(:attendee, details.attendee_email, details)

      assert %Swoosh.Email{} = att_email
      assert att_email.to == [{"Jane Attendee", "attendee@example.com"}]
      assert att_email.subject == "Appointment Confirmed - 15 Jan with John Organizer"
    end

    test "reminder templates address each party with their own subject" do
      details = build_appointment_details()

      org_email = AppointmentReminder.render(:organizer, details.organizer_email, details)
      att_email = AppointmentReminder.render(:attendee, details.attendee_email, details)

      assert org_email.to == [{"John Organizer", "organizer@example.com"}]
      assert org_email.subject =~ "Meeting with Jane Attendee in 30 minutes"

      assert att_email.to == [{"Jane Attendee", "attendee@example.com"}]
      assert att_email.subject == "Reminder: Our meeting is in 30 minutes"
    end

    test "cancellation templates address each party with their own subject" do
      details = build_appointment_details()

      org_email =
        AppointmentCancellation.render(:organizer, details.organizer_email, details)

      att_email =
        AppointmentCancellation.render(:attendee, details.attendee_email, details)

      assert org_email.to == [{"John Organizer", "organizer@example.com"}]
      assert org_email.subject == "Meeting Cancelled - 15 Jan with Jane Attendee"

      assert att_email.to == [{"Jane Attendee", "attendee@example.com"}]
      assert att_email.subject == "Meeting Cancelled - 15 Jan with John Organizer"
    end
  end

  describe "send_external_booking_change/3" do
    test "tells the organizer the booking was deleted externally" do
      user = insert(:user)
      meeting = insert(:meeting, organizer_user: user)

      assert {:ok, _response} =
               EmailService.send_external_booking_change(
                 meeting,
                 meeting.organizer_email,
                 :deleted
               )

      email = next_email()
      assert [{_name, address}] = email.to
      assert address == meeting.organizer_email
      assert email.subject =~ "was deleted from your external calendar"
      assert_no_more_emails()
    end

    test "tells the organizer the booking was rescheduled externally" do
      user = insert(:user)
      meeting = insert(:meeting, organizer_user: user)

      assert {:ok, _response} =
               EmailService.send_external_booking_change(
                 meeting,
                 meeting.organizer_email,
                 :modified
               )

      email = next_email()
      assert [{_name, address}] = email.to
      assert address == meeting.organizer_email
      assert email.subject =~ "was rescheduled in your external calendar"
      assert_no_more_emails()
    end
  end

  describe "send_event_update_notification/2" do
    test "sends the update to the address given" do
      details = build_event_update_details()

      assert {:ok, _response} =
               EmailService.send_event_update_notification("attendee@example.com", details)

      email = next_email()
      assert email.to == [{"", "attendee@example.com"}]
      assert email.subject =~ "Updated Event"
      assert_no_more_emails()
    end

    test "names the new title and lists every change" do
      # `:title` and `:location` are two of the four change kinds the templates
      # know how to render; anything else is dropped silently.
      details =
        build_event_update_details(%{
          event_title: "Rescheduled Standup",
          changes: [
            {:location, "Room A", "Room C"},
            {:title, "Daily Standup", "Rescheduled Standup"}
          ]
        })

      assert {:ok, _response} =
               EmailService.send_event_update_notification("colleague@example.com", details)

      email = next_email()
      assert email.to == [{"", "colleague@example.com"}]
      assert email.subject =~ "Rescheduled Standup"
      assert email.text_body =~ "Location: Room A → Room C"
      assert email.text_body =~ "Title: Daily Standup → Rescheduled Standup"
      assert email.html_body =~ "Room C"
    end
  end

  describe "send_integration_unhealthy_notification/3" do
    test "names the calendar integration in the subject" do
      user = build_user_data(%{email: "owner@example.com", name: "Integration Owner"})
      integration = %{id: System.unique_integer([:positive]), provider: :google}

      assert {:ok, _response} =
               EmailService.send_integration_unhealthy_notification(user, integration, :calendar)

      email = next_email()
      assert email.to == [{"Integration Owner", "owner@example.com"}]
      assert email.subject == "Your calendar integration may need attention"
      assert_no_more_emails()
    end

    test "names the video integration in the subject" do
      user = build_user_data(%{email: "owner@example.com"})
      integration = %{id: System.unique_integer([:positive]), provider: :zoom}

      assert {:ok, _response} =
               EmailService.send_integration_unhealthy_notification(user, integration, :video)

      email = next_email()
      assert email.to == [{"Test User", "owner@example.com"}]
      assert email.subject == "Your video integration may need attention"
      assert_no_more_emails()
    end
  end

  describe "send_integration_reauth_notification/3" do
    test "names a video provider in the subject by its display name" do
      user = build_user_data(%{email: "owner@example.com"})

      integration = %{
        id: System.unique_integer([:positive]),
        provider: "nextcloud_talk",
        sync_error: "Nextcloud refused the app password."
      }

      assert {:ok, _response} =
               EmailService.send_integration_reauth_notification(user, integration, :video)

      email = next_email()
      assert email.subject == "Reconnect your Nextcloud Talk integration"
      assert_no_more_emails()
    end
  end

  describe "send_integration_reauth_reminder/3" do
    test "delivers the reminder to the owner" do
      user = build_user_data(%{email: "owner@example.com"})
      integration = %{id: System.unique_integer([:positive]), provider: "google"}

      assert {:ok, _response} =
               EmailService.send_integration_reauth_reminder(user, integration, :calendar)

      email = next_email()
      assert email.subject == "Reminder: reconnect your Google Calendar integration"
      assert_no_more_emails()
    end
  end

  describe "send_integration_paused_notification/4" do
    test "delivers the paused notice to the owner" do
      user = build_user_data(%{email: "owner@example.com", name: "Integration Owner"})
      integration = %{id: System.unique_integer([:positive]), provider: :zoom}

      assert {:ok, _response} =
               EmailService.send_integration_paused_notification(user, integration, :video, 14)

      email = next_email()
      assert email.to == [{"Integration Owner", "owner@example.com"}]
      assert email.subject == "Your video integration has been paused"
      assert email.text_body =~ "after 14 days of failed health checks"
      assert_no_more_emails()
    end
  end

  describe "send_calendar_change_error/3" do
    test "tells the organiser in their own language, in words and never a raw reason" do
      organizer = insert(:user, locale: "de")

      meeting =
        insert(:meeting,
          title: "Intro <Ada>",
          organizer_user_id: organizer.id,
          organizer_email: "sam@example.com"
        )

      for reason <- [:server_error, "{:http_error, 507}", "Calendar operation crashed: boom"] do
        assert {:ok, _response} =
                 EmailService.send_calendar_change_error(meeting, :update, reason)

        email = next_email()
        assert [{_name, "sam@example.com"}] = email.to
        assert email.subject =~ "Aktion erforderlich: „Intro <Ada>“"
        assert email.html_body =~ "Intro &lt;Ada&gt;"
        assert email.html_body =~ "Ihr Kalender ist nicht auf dem aktuellen Stand"

        for body <- [email.html_body, email.text_body] do
          refute body =~ ~r/\b507\b/
          refute body =~ "boom"
        end
      end

      assert_no_more_emails()
    end
  end

  describe "send_calendar_sync_error/2" do
    test "delivers the sync failure notice to the organiser" do
      meeting = insert(:meeting, organizer_name: "Sam Host", organizer_email: "sam@example.com")

      assert {:ok, _response} = EmailService.send_calendar_sync_error(meeting, :timeout)

      email = next_email()
      assert email.to == [{"Sam Host", "sam@example.com"}]
      assert email.subject == "⚠️ Calendar Sync Error - Manual Action Required"
      assert_no_more_emails()
    end
  end

  describe "send_reschedule_request/1" do
    test "asks the attendee, not the organizer, to pick a new time" do
      user = insert(:user)
      meeting = insert(:meeting, organizer_user: user)

      assert {:ok, _response} = EmailService.send_reschedule_request(meeting)

      email = next_email()
      assert [{_name, address}] = email.to
      assert address == meeting.attendee_email
      assert email.subject =~ "Reschedule Request: #{meeting.title}"
      assert_no_more_emails()
    end
  end
end
