defmodule TymeslotWeb.Live.Scheduling.GuestCountFlowTest do
  @moduledoc """
  The booking form of a meeting type that asks how many people are coming
  instead of the guests' addresses, walked on every theme in
  `TymeslotWeb.ThemeTestMatrix` through the picker's own buttons, and kept
  when the page loses its connection and mounts again.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers

  alias Tymeslot.AppEnv
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.ThemeTestMatrix

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    captcha = AppEnv.get_env(:tymeslot, :captcha, [])
    with_scoped_config(:tymeslot, :captcha, Keyword.put(captcha, :booking_enabled, false))

    TestMocks.setup_all_mocks()

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "headcounter",
        booking_theme: Map.fetch!(tags, :theme_id),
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

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    insert(:calendar_integration, user: user, is_active: true)

    %{profile: profile, user: user}
  end

  defp people(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("[data-testid='guest-count-people']")
    |> Floki.text()
    |> String.trim()
  end

  # The button relays its press to the page's own process, so the page is
  # asked for its state once before it is read again.
  defp press(view, button) do
    view |> element("[data-testid='guest-count-#{button}']") |> render_click()
    _drained = :sys.get_state(view.pid)
    view
  end

  defp submit(view, email) do
    view
    |> form("form[phx-submit='submit']", %{
      "booking" => %{"name" => "Family Booker", "email" => email, "message" => ""}
    })
    |> render_submit()

    _drained = :sys.get_state(view.pid)
    view
  end

  # What a browser does when the socket drops: the page is mounted again from
  # the address bar, and the form the old page held is sent back under the
  # event the new page's form names for it. `sent` overrides what the old
  # page's number field held.
  defp reconnect(view, typed, sent \\ nil) do
    [held] =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.attribute("input[name='guest_count'][form='booking-form']", "value")

    {:ok, view, _html} = live(build_conn(), last_patched_url(view))
    assert people(view) == "1"

    form = view |> element("#booking-form") |> render() |> Floki.parse_fragment!()
    [event] = Floki.attribute(form, "phx-auto-recover")
    [target] = Floki.attribute(form, "phx-target")

    view
    |> with_target("[data-phx-component='#{target}']")
    |> render_change(event, %{"booking" => typed, "guest_count" => sent || held})

    _drained = :sys.get_state(view.pid)
    view
  end

  for theme <- ThemeTestMatrix.all() do
    describe "#{theme.name}: a type that asks for a number" do
      @describetag theme_id: theme.id

      setup %{user: user} = tags do
        meeting_type =
          insert(
            :meeting_type,
            [
              user: user,
              duration_minutes: 30,
              name: "Family Tour",
              is_active: true,
              allow_guests: true,
              guest_mode: :number
            ] ++ Map.get(tags, :type_attrs, [])
          )

        %{meeting_type: meeting_type}
      end

      @tag :capture_log
      test "books for the number picked, and the confirmation repeats it", %{
        conn: conn,
        profile: profile
      } do
        view = navigate_to_booking_form(conn, profile, nil)

        refute has_element?(view, "[data-testid='guest-toggle']")
        assert people(view) == "1"

        view |> press("more") |> press("more") |> press("more") |> press("fewer")
        assert people(view) == "3"

        submit(view, "family@example.com")

        assert has_element?(view, "[data-testid='confirmation-heading']")
        assert render(view) =~ "3 people"

        assert [%{unnamed_guests: 2} = meeting] =
                 Repo.all_by(MeetingSchema, attendee_email: "family@example.com")

        assert Guests.list_for_meeting(meeting.id) == []
      end

      @tag :capture_log
      test "keeps the number picked when the page reconnects", %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)
        view |> press("more") |> press("more")

        view = reconnect(view, %{"name" => "Family Booker"})

        assert people(view) == "3"
        assert has_element?(view, "#booking-form input[value='Family Booker']")

        submit(view, "family@example.com")

        assert [%{unnamed_guests: 2}] =
                 Repo.all_by(MeetingSchema, attendee_email: "family@example.com")
      end

      @tag :capture_log
      @tag type_attrs: [max_guests_per_booking: 2]
      test "cuts a tampered number to the type's limit on reconnecting", %{
        conn: conn,
        profile: profile
      } do
        view =
          conn |> navigate_to_booking_form(profile, nil) |> reconnect(%{"name" => "A"}, "500")

        assert people(view) == "3"
      end

      # A change of the form can carry a number older than the last press.
      @tag :capture_log
      test "an ordinary change of the form leaves the number alone", %{
        conn: conn,
        profile: profile
      } do
        view = navigate_to_booking_form(conn, profile, nil)
        view |> press("more") |> press("more")

        view
        |> element("#booking-form")
        |> render_change(%{"booking" => %{"name" => "Ada"}, "guest_count" => "1"})

        _drained = :sys.get_state(view.pid)
        assert people(view) == "3"
      end

      @tag :capture_log
      @tag type_attrs: [max_participants: 10]
      test "a group booking's confirmation says how many spots it takes", %{
        conn: conn,
        profile: profile
      } do
        view = navigate_to_booking_form(conn, profile, nil)

        view |> press("more") |> press("more") |> submit("family@example.com")

        assert view |> element("[data-testid='group-session-line']") |> render() =~
                 "you have 3 of 10 spots"
      end

      @tag :capture_log
      test "never goes below the booker", %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        assert view |> press("fewer") |> people() == "1"
      end

      @tag :capture_log
      @tag type_attrs: [max_guests_per_booking: 1]
      test "stops at the type's limit and says so", %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        assert view |> element("[data-testid='guest-count-hint']") |> render() =~
                 "up to 2 people"

        view |> press("more") |> press("more")

        assert people(view) == "2"
        assert render(view) =~ "This booking can be for up to 2 people."
      end

      @tag :capture_log
      @tag type_attrs: [max_participants: 3]
      test "keeps a group slot's hidden seats to itself until they run out", %{
        conn: conn,
        profile: profile
      } do
        view = navigate_to_booking_form(conn, profile, nil)
        refute view |> element("[data-testid='guest-count-hint']") |> render() =~ "up to"

        view |> press("more") |> press("more")

        assert has_element?(view, "[data-testid='guest-count-more'][aria-disabled='false']")

        press(view, "more")
        assert people(view) == "3"
        assert render(view) =~ "This booking can be for up to 3 people."
      end
    end
  end
end
