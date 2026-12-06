defmodule TymeslotWeb.Live.Scheduling.BookingSubmitTimingTest do
  @moduledoc """
  The time-to-submit check on the booking form, on every registered theme:
  a booking sent the instant the form appears is refused with a message the
  booker can act on, books nothing, and goes through when sent again a
  second later. Run per theme because each theme's journey opens the form
  its own way, and a form that never starts its clock would let every submit
  through.
  """
  # Sets the global threshold.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :bookings
  @moduletag :security
  @moduletag :integration
  @moduletag sync: :app_env

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SubmitTiming
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Live.Scheduling.PreviewMode
  alias TymeslotWeb.ThemeTestMatrix

  @timezone "Etc/UTC"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    RateLimiter.clear_all()
    AvailabilityCache.clear_all()
    TestMocks.setup_email_mocks()
    TestMocks.setup_subscription_mocks()

    Tymeslot.CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    previous = Application.get_env(:tymeslot, SubmitTiming)
    Application.put_env(:tymeslot, SubmitTiming, min_ms: 1_000)
    on_exit(fn -> Application.put_env(:tymeslot, SubmitTiming, previous) end)

    :ok
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp attendee(slug), do: %{name: "Ada Lovelace", email: "timing-#{slug}@example.com"}

  defp wait_a_second, do: freeze_clock(DateTime.add(Clock.utc_now(), 1, :second))

  for theme <- ThemeTestMatrix.registered() do
    describe "#{theme.name}" do
      @describetag theme_id: theme.id
      @describetag slug: theme.slug

      @tag :capture_log
      test "refuses a booking sent as the form appears, then books it sent again a second later",
           %{conn: conn, theme_id: theme_id, slug: slug} do
        %{user: user, profile: profile} =
          seed_booking_account(theme_id, "timing-#{slug}", @timezone)

        view = open(conn, "/#{profile.username}?timezone=#{@timezone}")
        BookingDriver.book(view, until: :attendee)

        html = BookingDriver.submit(view, attendee(slug))

        assert html =~ SubmitTiming.message()
        refute Repo.get_by(MeetingSchema, organizer_user_id: user.id)

        wait_a_second()
        BookingDriver.submit(view, attendee(slug))

        meeting = Repo.get_by!(MeetingSchema, organizer_user_id: user.id)
        assert meeting.attendee_email == "timing-#{slug}@example.com"
      end
    end
  end

  @tag :capture_log
  test "an owner previewing their own page is not timed", %{conn: conn} do
    %{user: user, profile: profile} = seed_booking_account("1", "timing-preview", @timezone)

    view = open(conn, PreviewMode.owner_path(profile.username, user.id))
    html = BookingDriver.book(view, attendee: attendee("preview"))

    assert html =~ ~s(data-intent="restart")
    refute html =~ SubmitTiming.message()
  end
end
