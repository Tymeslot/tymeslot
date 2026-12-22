defmodule TymeslotWeb.BookingHoneypotTest do
  use TymeslotWeb.LiveCase, async: true
  @moduletag :utils

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers

  alias Tymeslot.AppEnv
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @moduledoc """
  Tests for honeypot-based bot detection in booking flow.

  Note: Honeypot detection happens *before* reCAPTCHA verification,
  so these tests validate that bot attempts are caught early without
  requiring Google API calls or valid reCAPTCHA tokens.
  """

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    # Disable reCAPTCHA so these tests focus on honeypot detection only,
    # regardless of RECAPTCHA_BOOKING_ENABLED environment variable.
    old_cfg = AppEnv.get_env(:tymeslot, :captcha, [])
    with_scoped_config(:tymeslot, :captcha, Keyword.put(old_cfg, :booking_enabled, false))

    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    # Create a user with a profile and event type for booking
    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "honeypot-user",
        timezone: "America/New_York"
      )

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    # Calendar integration is required for booking flow
    insert(:calendar_integration,
      user: user,
      provider: "google",
      is_active: true
    )

    event_type = insert(:meeting_type, user: user, duration_minutes: 30, is_active: true)

    # Create weekly availability
    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    %{user: user, profile: profile, event_type: event_type}
  end

  defp honeypot_booking_form(view, website_value) do
    params = %{
      "name" => "Honeypot Bot",
      "email" => "bot@example.com",
      "message" => "I am a bot",
      "feedback" => website_value
    }

    view
    |> form("form[data-testid='booking-form']", %{"booking" => params})
    |> render_submit()
  end

  test "honeypot submission with filled hidden field is dropped", %{
    conn: conn,
    profile: profile,
    event_type: event_type
  } do
    view = navigate_to_booking_form(conn, profile, event_type)

    # Submit with honeypot filled
    honeypot_booking_form(view, "http://bot.example")

    # Looks exactly like a real booking: the confirmation step, no flash
    html = render(view)
    assert html =~ "Meeting Confirmed!"
    assert html =~ "bot@example.com"
    refute html =~ "submitted successfully"

    # Should NOT create a meeting
    assert Repo.aggregate(MeetingSchema, :count, :id) == 0
  end

  test "a honeypot submission is counted as blocked, though the booker is shown success", %{
    conn: conn,
    profile: profile,
    event_type: event_type
  } do
    ref = TelemetryCapture.attach([[:tymeslot, :booking, :submission_blocked]])
    view = navigate_to_booking_form(conn, profile, event_type)

    honeypot_booking_form(view, "http://bot.example")

    # The step component relays the submit to the LiveView as a message, so it
    # may still be unhandled when `render_submit/1` returns; a render waits for it.
    render(view)

    assert_received {[:tymeslot, :booking, :submission_blocked], ^ref, %{count: 1}, metadata}
    assert metadata == %{reason: :honeypot}
    refute_received {[:tymeslot, :booking, :submission_blocked], ^ref, _measurements, _metadata}
  end

  test "honeypot submission with whitespace-only value is dropped", %{
    conn: conn,
    profile: profile,
    event_type: event_type
  } do
    view = navigate_to_booking_form(conn, profile, event_type)

    honeypot_booking_form(view, "   ")

    assert render(view) =~ "Meeting Confirmed!"
    assert Repo.aggregate(MeetingSchema, :count, :id) == 0
  end

  test "normal booking with empty honeypot field succeeds", %{
    conn: conn,
    profile: profile,
    event_type: event_type
  } do
    view = navigate_to_booking_form(conn, profile, event_type)

    # Submit WITHOUT filling honeypot (normal user)
    params = %{
      "name" => "John Doe",
      "email" => "john@example.com",
      "message" => "Looking forward to meeting",
      "feedback" => ""
    }

    view
    |> form("form[data-testid='booking-form']", %{"booking" => params})
    |> render_submit()

    # Wait for the booking to be processed
    wait_until(fn -> render(view) =~ "Meeting Confirmed!" end)

    # The confirmation step is the feedback: no success toast above it
    refute render(view) =~ "submitted successfully"

    # Should create the meeting
    assert Repo.aggregate(MeetingSchema, :count, :id) == 1
  end
end
