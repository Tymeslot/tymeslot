defmodule TymeslotWeb.Live.Scheduling.GoogleCalendarBookingJourneyTest do
  @moduledoc """
  A booker who keeps their calendar in Google adds the meeting from the
  confirmation step: the "Add to Google Calendar" link, followed, lands on
  Google Calendar's new-event form prefilled with the meeting just booked.
  Walked on every theme in `TymeslotWeb.ThemeTestMatrix`, since each draws
  its own confirmation step.
  """
  use TymeslotWeb.LiveCase, async: false

  @moduletag :bookings
  @moduletag :scheduling
  @moduletag :integration

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]

  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @timezone "America/New_York"
  @attendee %{name: "Grace Booker", email: "grace@example.com"}

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    RateLimiter.clear_all()
    AvailabilityCache.clear_all()
    TestMocks.setup_all_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    :ok
  end

  for theme <- ThemeTestMatrix.all() do
    @theme theme

    @tag :capture_log
    test "#{theme.name}: the confirmation's Google link adds the booked meeting" do
      %{user: user, profile: profile} =
        seed_booking_account(@theme.id, "gcal-#{@theme.slug}", @timezone)

      {:ok, view, _html} =
        live(build_conn(), ~p"/#{profile.username}/quick-chat?timezone=#{@timezone}")

      BookingDriver.book(view, attendee: @attendee)

      meeting = Repo.get_by!(MeetingSchema, organizer_user_id: user.id)
      link = "[data-testid='add-to-google-calendar']"

      assert has_element?(view, "#{link}[target='_blank']")

      [href] =
        view
        |> render()
        |> Floki.parse_document!()
        |> Floki.attribute(link, "href")

      assert href == "/#{profile.username}/meeting/#{meeting.uid}/google-calendar"

      conn = get(build_conn(), href)

      assert [google] = get_resp_header(conn, "location")
      assert "https://calendar.google.com/calendar/render?" <> query = google
      params = URI.decode_query(query)

      assert params["text"] =~ "Quick Chat"
      assert params["dates"] == "#{utc_stamp(meeting.start_time)}/#{utc_stamp(meeting.end_time)}"
    end
  end

  defp utc_stamp(datetime), do: Calendar.strftime(datetime, "%Y%m%dT%H%M%SZ")
end
