defmodule Tymeslot.EmailTestHelpers do
  @moduledoc """
  Helper functions for email testing.

  Provides factory functions to build test data for email templates,
  ensuring consistent test data across all email-related tests.
  """

  alias Tymeslot.Emails.Shared.Formatting

  @doc """
  Builds appointment details map for testing email templates: every key
  `Tymeslot.Emails.AppointmentBuilder.from_meeting/1` answers with for a
  one-to-one video booking with a reminder, and no other. The booking belongs
  to no stored host, so what is looked up by `:organizer_user_id` or
  `:booking_page_id` finds nothing unless a test gives them. A `:location` of
  another name is a place, and the guests' link follows `:meeting_url`, as in
  the real payload.

  ## Options

    * `:uid` - Meeting UID (default: auto-generated)
    * `:title` - Meeting title (default: "Test Meeting")
    * `:organizer_name` - Organizer full name (default: "John Organizer")
    * `:organizer_email` - Organizer email (default: "organizer@example.com")
    * `:organizer_title` - Organizer title (default: "Product Manager")
    * `:attendee_name` - Attendee full name (default: "Jane Attendee")
    * `:attendee_email` - Attendee email (default: "attendee@example.com")
    * `:attendee_phone` - Attendee phone (default: "+1-555-0123")
    * `:attendee_company` - Attendee company (default: "Acme Corp")
    * `:attendee_message` - Attendee message (default: "Looking forward to discussing the project")
    * `:date` - Meeting date (default: 2026-01-15)
    * `:start_time` - Start datetime UTC (default: 2026-01-15 14:00:00Z)
    * `:end_time` - End datetime UTC (default: 2026-01-15 15:00:00Z)
    * `:start_time_owner_tz` - Start datetime in organizer TZ (default: same as start_time)
    * `:end_time_owner_tz` - End datetime in organizer TZ (default: same as end_time)
    * `:start_time_attendee_tz` - Start datetime in attendee TZ (default: start_time in America/New_York)
    * `:end_time_attendee_tz` - End datetime in attendee TZ (default: end_time in America/New_York)
    * `:duration` - Duration in minutes (default: 60)
    * `:location` - Location (default: "Video Call")
    * `:meeting_type` - Meeting type (default: "Discovery Call")
    * `:reschedule_url` - Reschedule URL (default: generated)
    * `:cancel_url` - Cancel URL (default: generated)
    * `:meeting_url` - Video meeting URL (default: generated)
    * `:organizer_video_url` - Organizer video URL (default: generated)
    * `:attendee_video_url` - Attendee video URL (default: generated)
    * `:view_url` - View meeting URL (default: generated)
  * `:reminder_time` - Reminder time text (default: "30 minutes")
  * `:reminders_summary` - Reminder summary text
  * `:reminders_enabled` - Whether reminders are enabled
  * `:time_until` - Time until meeting (default: "30 minutes")

  ## Examples

      iex> build_appointment_details()
      %{uid: "test-uid-...", organizer_email: "organizer@example.com", ...}

      iex> build_appointment_details(%{organizer_email: "custom@example.com"})
      %{uid: "test-uid-...", organizer_email: "custom@example.com", ...}

  """
  @spec build_appointment_details(map()) :: map()
  def build_appointment_details(overrides \\ %{}) do
    uid = Map.get(overrides, :uid, "test-uid-#{System.unique_integer([:positive])}")
    location = Map.get(overrides, :location, "Video Call")
    meeting_url = Map.get(overrides, :meeting_url, "https://meet.example.com/#{uid}")
    base_url = "https://tymeslot.example.com"

    defaults = %{
      uid: uid,
      title: "Test Meeting",
      summary: "Test Meeting Summary",
      description: "Test meeting description with details",
      organizer_user_id: nil,
      organizer_name: "John Organizer",
      organizer_email: "organizer@example.com",
      organizer_title: "Product Manager",
      organizer_avatar_url: nil,
      organizer_contact_info: "Contact me anytime",
      organizer_locale: "en",
      organizer_time_format: nil,
      organizer_note: nil,
      booking_page_id: nil,
      booking_page_name: nil,
      booking_payment: nil,
      address_form: nil,
      attendee_name: "Jane Attendee",
      attendee_email: "attendee@example.com",
      attendee_phone: "+1-555-0123",
      attendee_company: "Acme Corp",
      attendee_message: "Looking forward to discussing the project",
      attendee_locale: "en",
      unnamed_guests: 0,
      custom_field_answers: %{},
      custom_fields_snapshot: [],
      date: ~D[2026-01-15],
      start_time: ~U[2026-01-15 14:00:00Z],
      end_time: ~U[2026-01-15 15:00:00Z],
      start_time_owner_tz: ~U[2026-01-15 14:00:00Z],
      end_time_owner_tz: ~U[2026-01-15 15:00:00Z],
      # The booker's times in the booker's zone: 14:00 UTC is 09:00 EST.
      start_time_attendee_tz: DateTime.shift_zone!(~U[2026-01-15 14:00:00Z], "America/New_York"),
      end_time_attendee_tz: DateTime.shift_zone!(~U[2026-01-15 15:00:00Z], "America/New_York"),
      attendee_timezone: "America/New_York",
      duration: 60,
      capacity: 1,
      ical_sequence: 0,
      location: location,
      location_details: location,
      location_type: if(location == "Video Call", do: :video, else: :in_person),
      meeting_type: "Discovery Call",
      reschedule_url: "#{base_url}/reschedule/#{uid}",
      cancel_url: "#{base_url}/cancel/#{uid}",
      meeting_url: meeting_url,
      organizer_video_url: "https://meet.example.com/#{uid}?role=host",
      attendee_video_url: "https://meet.example.com/#{uid}?role=guest",
      guest_video_url: meeting_url,
      view_url: "#{base_url}/meetings/#{uid}",
      calendar_ics_url: "#{base_url}/johndoe/meeting/#{uid}/calendar.ics",
      google_calendar_url: "#{base_url}/johndoe/meeting/#{uid}/google-calendar",
      booking_url: "#{base_url}/johndoe",
      abuse_report_url: nil,
      reminder_time: "30 minutes",
      reminder_raw: %{value: 30, unit: "minutes"},
      reminders_summary: "I'll send you a reminder 30 minutes before our appointment.",
      reminders_enabled: true,
      time_until: "30 minutes",
      time_until_friendly: "in 30 minutes",
      default_reminder_time: "15 minutes"
    }

    Map.merge(defaults, overrides)
  end

  @doc """
  Builds the payload the series emails render (`Tymeslot.Emails.SeriesBuilder`'s
  shape): a weekly series of `count` sessions a week apart, each session a
  `build_appointment_details/1` map. `overrides` are merged into the payload;
  `:session` overrides are merged into every session.
  """
  @spec build_series_details(pos_integer(), map()) :: map()
  def build_series_details(count \\ 3, overrides \\ %{}) do
    {session_overrides, overrides} = Map.pop(overrides, :session, %{})
    series_uid = "9a1b2c3d-0000-4000-8000-#{String.pad_leading("#{count}", 12, "0")}"

    sessions =
      for position <- 1..count do
        shift = &DateTime.add(&1, 7 * (position - 1), :day)
        uid = "series-session-#{position}"

        %{uid: uid}
        |> build_appointment_details()
        |> then(fn details ->
          Map.merge(details, %{
            start_time: shift.(details.start_time),
            end_time: shift.(details.end_time),
            start_time_owner_tz: shift.(details.start_time_owner_tz),
            end_time_owner_tz: shift.(details.end_time_owner_tz),
            start_time_attendee_tz: shift.(details.start_time_attendee_tz),
            end_time_attendee_tz: shift.(details.end_time_attendee_tz),
            position: position,
            series_count: count,
            dashboard_url:
              "https://tymeslot.example.com/dashboard/meetings?meeting=m-#{position}",
            video_pending: false
          })
        end)
        |> Map.merge(session_overrides)
      end

    first = hd(sessions)

    Map.merge(
      %{
        series: %Tymeslot.BookingSeries.SeriesSchema{
          uid: series_uid,
          mode: :recurring,
          frequency: :weekly,
          interval: 1,
          occurrences_count: count
        },
        sessions: sessions,
        count: count,
        meeting_type: first.meeting_type,
        duration: first.duration,
        attendee_name: first.attendee_name,
        attendee_email: first.attendee_email,
        attendee_locale: "en",
        organizer_name: first.organizer_name,
        organizer_email: first.organizer_email,
        organizer_title: first.organizer_title,
        organizer_avatar_url: nil,
        organizer_locale: "en",
        series_url: "https://tymeslot.example.com/johndoe/series/#{series_uid}",
        total: nil
      },
      overrides
    )
  end

  @doc """
  Formats a date for test assertions, in the locale the assertion expects.
  """
  @spec format_date_short(Date.t(), String.t()) :: String.t()
  def format_date_short(date, locale \\ "en") do
    Formatting.format_date_short(date, locale)
  end

  @doc """
  Formats a time for test assertions, in the locale the assertion expects.
  """
  @spec format_time(DateTime.t(), String.t()) :: String.t()
  def format_time(datetime, locale \\ "en") do
    Formatting.format_time(datetime, locale)
  end

  @doc """
  Builds user data for authentication email tests.
  """
  @spec build_user_data(map()) :: map()
  def build_user_data(overrides \\ %{}) do
    defaults = %{
      id: System.unique_integer([:positive]),
      email: "user@example.com",
      name: "Test User",
      full_name: "Test User",
      username: "testuser",
      email_verified: false,
      email_verified_at: nil
    }

    Map.merge(defaults, overrides)
  end

  @doc """
  Builds invitation details for calendar invitation email tests.
  """
  @spec build_invitation_details(map()) :: map()
  def build_invitation_details(overrides \\ %{}) do
    now = DateTime.utc_now()

    defaults = %{
      event_title: "Test Event",
      event_uid: "test-uid-#{System.unique_integer([:positive])}",
      start_time: now,
      end_time: DateTime.add(now, 3600, :second),
      date: DateTime.to_date(now),
      duration: 60,
      location: nil,
      description: nil,
      organizer_name: "Test Organiser",
      organizer_email: "organiser@example.com"
    }

    Map.merge(defaults, overrides)
  end

  @doc """
  Builds event update details for event update notification email tests.
  """
  @spec build_event_update_details(map()) :: map()
  def build_event_update_details(overrides \\ %{}) do
    now = DateTime.utc_now()

    defaults = %{
      event_title: "Updated Event",
      event_uid: "test-uid-#{System.unique_integer([:positive])}",
      start_time: now,
      end_time: DateTime.add(now, 3600, :second),
      date: DateTime.to_date(now),
      duration: 60,
      location: "Room B",
      description: "Updated agenda",
      organizer_name: "Test Organiser",
      organizer_email: "organiser@example.com",
      changes: [{:location, "Room A", "Room B"}]
    }

    Map.merge(defaults, overrides)
  end
end
