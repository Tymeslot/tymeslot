defmodule Tymeslot.Emails.AppointmentBuilderTest do
  use Tymeslot.DataCase, async: true
  @moduletag :emails

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.Templates.AppointmentReminder
  alias Tymeslot.EmailTestHelpers
  alias Tymeslot.Locales
  alias Tymeslot.Profiles
  alias TymeslotWeb.Endpoint

  import Tymeslot.MeetingTestHelpers

  describe "from_meeting/1" do
    test "converts meeting to appointment details with all required fields" do
      %{user: user, profile: profile} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      result = AppointmentBuilder.from_meeting(meeting)

      # Base meeting details. `uid` is the calendar event's UID, which the
      # attendee's `.ics` must share with the organiser's event; the booking's
      # own uid only travels inside the action links.
      assert result.uid == meeting.calendar_uid
      refute result.uid == meeting.uid
      assert result.title == meeting.title
      assert result.start_time == meeting.start_time
      assert result.end_time == meeting.end_time
      assert result.duration == meeting.duration
      assert result.meeting_type == meeting.meeting_type

      # Date extraction
      assert result.date == DateTime.to_date(meeting.start_time)

      # Participant details
      assert result.organizer_name == meeting.organizer_name
      assert result.organizer_email == meeting.organizer_email
      assert result.attendee_name == meeting.attendee_name
      assert result.attendee_email == meeting.attendee_email

      # URLs: built from the uid and id now, never read from the stored copy. This
      # host has no username, so they take the uid-only form.
      base = Endpoint.url()
      assert result.view_url == "#{base}/dashboard/meetings?meeting=#{meeting.id}"
      assert result.reschedule_url == "#{base}/meeting/#{meeting.uid}/reschedule"
      assert result.cancel_url == "#{base}/meeting/#{meeting.uid}/cancel"
      # The calendar entries are served only under a username.
      assert result.calendar_ics_url == nil
      assert result.google_calendar_url == nil

      # Timezone conversions: the same instants, expressed in each party's zone
      assert result.attendee_timezone == meeting.attendee_timezone
      assert %DateTime{time_zone: owner_tz} = result.start_time_owner_tz
      assert owner_tz == profile.timezone
      assert %DateTime{time_zone: ^owner_tz} = result.end_time_owner_tz
      assert %DateTime{time_zone: "America/New_York"} = result.start_time_attendee_tz
      assert %DateTime{time_zone: "America/New_York"} = result.end_time_attendee_tz
      assert DateTime.compare(result.start_time_owner_tz, meeting.start_time) == :eq
      assert DateTime.compare(result.end_time_attendee_tz, meeting.end_time) == :eq
    end

    # A template tested on a key no payload has, or without one every payload
    # has, says nothing about the email that is sent.
    test "carries exactly the keys the template tests build their details with" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          location: nil,
          location_kind: :video,
          meeting_url: "https://meet.example.com/room",
          reminders: [%{value: 30, unit: "minutes"}]
        })

      details = AppointmentBuilder.from_meeting(meeting)
      test_details = EmailTestHelpers.build_appointment_details()

      assert Enum.sort(Map.keys(test_details)) == Enum.sort(Map.keys(details))
      assert test_details.location == details.location
      assert test_details.location_type == details.location_type
      assert test_details.reminder_raw == details.reminder_raw
    end

    test "carries the organizer's own locale, independent of the attendee's" do
      # The organizer's copy of every booking email renders in this locale;
      # the attendee's copy keeps `attendee_locale`.
      %{user: user} = create_user_with_profile()
      {:ok, user} = UserQueries.update_user_locale(user, "de")
      meeting = insert_meeting_for_user(user, %{attendee_locale: "fr"})

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.organizer_locale == "de"
      assert result.attendee_locale == "fr"
    end

    test "falls back to the default locale for an organizer who has chosen none" do
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user)

      assert AppointmentBuilder.from_meeting(meeting).organizer_locale ==
               Locales.admin_default_locale()
    end

    test "uses the meeting summary when the meeting has one" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          summary: "Quarterly roadmap review"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.summary == "Quarterly roadmap review"
    end

    test "falls back to the title when the meeting has no summary" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          summary: nil,
          title: "Discovery Call"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.summary == "Discovery Call"
    end

    test "uses the meeting description when the meeting has one" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          description: "Bring the latest funnel numbers."
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.description == "Bring the latest funnel numbers."
    end

    test "falls back to an empty description when the meeting has none" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600, description: nil})

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.description == ""
    end

    test "keeps a named place as the location of a meeting that also has a video room" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          location: "Head office (Main St 1)",
          location_kind: :in_person,
          meeting_url: "https://meet.example.com/room123"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.location == "Head office (Main St 1)"
      assert result.location_type == :in_person
      assert result.meeting_url == "https://meet.example.com/room123"
    end

    test "formats location as 'Video Call' when meeting_url is present" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          meeting_url: "https://meet.example.com/room123"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.location == "Video Call"
      assert result.location_details == "Video Call"
      assert result.meeting_url == "https://meet.example.com/room123"
    end

    test "uses meeting.location when meeting_url is not present" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          meeting_url: nil,
          location: "123 Main St, Conference Room A"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.location == "123 Main St, Conference Room A"
      assert result.location_details == "123 Main St, Conference Room A"
      assert result.meeting_url == nil
    end

    test "leaves location nil so the renderer substitutes the localised TBD label" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          meeting_url: nil,
          location: nil
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.location == nil
      assert result.location_details == nil
    end

    test "treats the legacy 'To be determined' placeholder as an unset location" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          meeting_url: nil,
          location: "To be determined"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.location == nil
      assert result.location_details == nil
    end

    test "includes video URLs for organizer and attendee when present" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          meeting_url: "https://meet.example.com/room123",
          organizer_video_url: "https://meet.example.com/room123?role=host",
          attendee_video_url: "https://meet.example.com/room123?role=guest"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.organizer_video_url == "https://meet.example.com/room123?role=host"
      assert result.attendee_video_url == "https://meet.example.com/room123?role=guest"
    end

    test "includes attendee optional fields when provided" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          attendee_phone: "+1-555-1234",
          attendee_company: "Acme Corp",
          attendee_message: "Looking forward to our discussion"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.attendee_phone == "+1-555-1234"
      assert result.attendee_company == "Acme Corp"
      assert result.attendee_message == "Looking forward to our discussion"
    end

    test "includes organizer title when provided" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          organizer_title: "Senior Product Manager"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.organizer_title == "Senior Product Manager"
    end

    test "includes organizer contact info" do
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.organizer_contact_info == "Reply to this email."
    end

    test "includes reminder time from meeting reminders" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          reminders: [%{value: 30, unit: "minutes"}]
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.reminder_time == "30 minutes"
      assert result.default_reminder_time == "30 minutes"
      assert result.reminders_enabled == true
    end

    test "counts only the reminders whose send time is still ahead" do
      %{user: user} = create_user_with_profile()

      # Two days out: the three-day reminder can no longer be sent.
      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 2 * 86_400,
          duration: 3600,
          reminders: [%{value: 30, unit: "minutes"}, %{value: 3, unit: "days"}]
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.reminders_summary ==
               "I'll send you a reminder 30 minutes before our appointment."
    end

    test "says no reminders are scheduled when every reminder's send time has passed" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          reminders: [%{value: 1, unit: "days"}]
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.reminders_enabled == false
      assert result.reminders_summary == "No reminder emails are scheduled for this appointment."
    end

    test "uses legacy reminder time fields when no reminder list exists" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          reminders: [],
          reminder_time: "1 hour",
          default_reminder_time: "15 minutes"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.reminder_time == "1 hour"
      assert result.default_reminder_time == "1 hour"
      assert result.reminders_enabled == true
    end

    test "handles meetings with no reminders configured" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          reminders: [],
          reminder_time: nil,
          default_reminder_time: nil
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.reminders_enabled == false
      assert result.reminder_time == nil
      assert result.default_reminder_time == nil
      assert result.reminders_summary == "No reminder emails are scheduled for this appointment."
    end

    test "converts times to organizer timezone" do
      %{user: user} = create_user_with_profile(%{timezone: "America/Chicago"})
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      result = AppointmentBuilder.from_meeting(meeting)

      assert %DateTime{time_zone: "America/Chicago"} = result.start_time_owner_tz
      assert %DateTime{time_zone: "America/Chicago"} = result.end_time_owner_tz

      # Converted, not shifted: the same instants as the stored UTC times
      assert DateTime.compare(result.start_time_owner_tz, meeting.start_time) == :eq
      assert DateTime.compare(result.end_time_owner_tz, meeting.end_time) == :eq
    end

    test "converts times to attendee timezone" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          attendee_timezone: "America/New_York"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.attendee_timezone == "America/New_York"
      assert %DateTime{time_zone: "America/New_York"} = result.start_time_attendee_tz
      assert %DateTime{time_zone: "America/New_York"} = result.end_time_attendee_tz

      # Converted, not shifted: the same instants as the stored UTC times
      assert DateTime.compare(result.start_time_attendee_tz, meeting.start_time) == :eq
      assert DateTime.compare(result.end_time_attendee_tz, meeting.end_time) == :eq
    end

    test "uses organizer timezone as fallback when attendee timezone is missing" do
      %{user: user, profile: profile} = create_user_with_profile(%{timezone: "America/Chicago"})

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          attendee_timezone: nil
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.attendee_timezone == profile.timezone
      assert %DateTime{time_zone: "America/Chicago"} = result.start_time_attendee_tz
      assert %DateTime{time_zone: "America/Chicago"} = result.end_time_attendee_tz
    end

    test "handles missing organizer_user_id gracefully with default timezone" do
      %{user: user} = create_user_with_profile(%{timezone: "America/Chicago"})

      meeting =
        Map.put(
          insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600}),
          :organizer_user_id,
          nil
        )

      result = AppointmentBuilder.from_meeting(meeting)

      # Falls back to the application default rather than the organizer's own zone
      default_timezone = Profiles.get_default_timezone()

      assert %DateTime{time_zone: ^default_timezone} = result.start_time_owner_tz
      assert %DateTime{time_zone: ^default_timezone} = result.end_time_owner_tz
    end

    test "includes time_until_friendly field" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          reminder_time: "30 minutes"
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.time_until_friendly == "in 30 minutes"
    end

    test "uses reminder interval when provided" do
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      result = AppointmentBuilder.from_meeting(meeting, %{value: 1, unit: "hours"})

      assert result.time_until == "1 hour"
      assert result.time_until_friendly == "in 1 hour"
    end

    test "propagates attendee_locale from meeting to appointment details" do
      %{user: user} = create_user_with_profile()
      # Default factory sets attendee_locale: "en"
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.attendee_locale == "en"
    end

    test "propagates non-English attendee_locale from meeting to appointment details" do
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600, attendee_locale: "de"})

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.attendee_locale == "de"
    end

    test "localized_reminder_label reflects attendee_locale" do
      %{user: user} = create_user_with_profile()

      en_meeting =
        insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600, attendee_locale: "en"})

      de_meeting =
        insert_meeting_for_user(user, %{start_offset: 7200, duration: 3600, attendee_locale: "de"})

      en_result = AppointmentBuilder.from_meeting(en_meeting, %{value: 15, unit: "minutes"})
      de_result = AppointmentBuilder.from_meeting(de_meeting, %{value: 15, unit: "minutes"})

      refute en_result.reminder_time == de_result.reminder_time
    end

    # German takes the dative after "in" and the accusative elsewhere.
    test "words a German lead time for the phrase it goes into" do
      %{user: user} = create_user_with_profile()
      two_days = %{value: 2, unit: "days"}

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 5 * 86_400,
          duration: 3600,
          attendee_locale: "de",
          reminders: [two_days]
        })

      {details, booked} =
        Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
          {AppointmentBuilder.from_meeting(meeting, two_days),
           AppointmentBuilder.from_meeting(meeting)}
        end)

      assert booked.reminders_summary =~ "2 Tage vor"
      assert details.time_until_friendly == "in 2 Tagen"

      guest_copy = AppointmentReminder.render(:attendee, "guest@example.com", details)

      host_copy =
        AppointmentReminder.render(
          :organizer,
          "host@example.com",
          Map.put(details, :organizer_locale, "de")
        )

      assert guest_copy.subject =~ "in 2 Tagen"
      assert guest_copy.html_body =~ ">2 Tage</span>"
      assert host_copy.subject =~ "in 2 Tagen"
    end

    test "threads custom_fields_snapshot and custom_field_answers through to appointment details" do
      %{user: user} = create_user_with_profile()

      snapshot = [
        %{
          "id" => "cf-text-001",
          "type" => "short_text",
          "label" => "Notes",
          "required" => true,
          "position" => 0
        }
      ]

      answers = %{"cf-text-001" => "Please bring documents."}

      meeting =
        insert_meeting_for_user(user, %{
          start_offset: 3600,
          duration: 3600,
          custom_fields_snapshot: snapshot,
          custom_field_answers: answers
        })

      result = AppointmentBuilder.from_meeting(meeting)

      assert result.custom_fields_snapshot == snapshot
      assert result.custom_field_answers == answers
    end
  end
end
