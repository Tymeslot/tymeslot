defmodule TymeslotWeb.E2E.PublicBookingTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles
  alias TymeslotWeb.E2E.BookerSteps

  @moduletag :e2e
  @moduletag :bookings

  test "visitor books a meeting through the public page", %{conn: conn} do
    user = create_onboarded_user()
    profile = Profiles.get_profile(user.id)

    # A calendar integration is required for the public booking page to be active
    insert(:calendar_integration, user_id: user.id, user: user)

    # Create a meeting type for the user
    {:ok, meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Discovery Call",
        duration_minutes: 30,
        is_active: true
      })

    slug = Slugs.to_slug(meeting_type)

    # Visit the public booking page
    conn =
      conn
      |> visit("/#{profile.username}/#{slug}")
      |> wait_for_live()

    # Pick the first available day, then its first time. Each waits for its
    # buttons first: the days and the times render after the LiveView
    # connects and loads them, so a bare `find` could see none yet.
    conn =
      conn
      |> BookerSteps.pick_first("[data-testid='calendar-day']:not([disabled])")
      |> BookerSteps.pick_first("[data-testid='time-slot']")

    # Click next to go to booking form
    conn = click(conn, "[data-testid='next-step']")

    # Fill in the booking form and submit straight from the email field,
    # typed key by key so it keeps focus. The fields reach the server only on
    # blur, so a click while the email field still has focus must land on an
    # enabled button and book first time.
    conn =
      conn
      |> assert_has("[data-testid='booking-form']")
      |> type("input[name='booking[name]']", "Jane Doe")
      |> type("input[name='booking[email]']", "jane@example.com")

    conn = click(conn, "[data-testid='submit-booking']")

    # Should see confirmation
    assert_has(conn, "[data-testid='confirmation-heading']")
  end
end
