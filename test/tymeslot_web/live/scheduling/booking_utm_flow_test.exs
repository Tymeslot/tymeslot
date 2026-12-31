defmodule TymeslotWeb.Live.Scheduling.BookingUtmFlowTest do
  @moduledoc """
  End-to-end integration test for UTM/tracking parameter threading
  through the public scheduling flow.

  Verifies that UTM and arbitrary tracking params present on the landing
  URL, and the site the visitor came from (the request's `Referer`), survive the four-step booking flow (overview → schedule → booking)
  and are persisted on the created meeting. This is what makes the
  analytics dashboard's source attribution work — without this thread,
  the page view event would carry the UTMs but the meeting row would not.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.AppEnv
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    # Disable reCAPTCHA so the booking form can be submitted without a
    # token. The branches under test (params threading + persistence)
    # are orthogonal to the security gate.
    old_cfg = AppEnv.get_env(:tymeslot, :captcha, [])
    with_scoped_config(:tymeslot, :captcha, Keyword.put(old_cfg, :booking_enabled, false))

    TestMocks.setup_all_mocks()

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "utm-host",
        booking_theme: "1",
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

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        name: "UTM Chat",
        is_active: true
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

    %{profile: profile, meeting_type: meeting_type, user: user}
  end

  @tag :capture_log
  test "UTM and tracking params from the landing URL persist on the created meeting", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    # The booking flow lands on the schedule step directly from
    # /:username/:slug, so the UTM params sit on that URL. The shared
    # scheduling LiveView macro must capture them in socket assigns at
    # mount and thread them into meeting_params at submit.
    conn = put_req_header(conn, "user-agent", "Mozilla/5.0 (Macintosh) Chrome/126.0.0.0")

    view = navigate_to_booking_form_with_tracking(conn, profile, meeting_type)

    view
    |> form("form[phx-submit='submit']", %{
      "booking" => %{
        "name" => "UTM User",
        "email" => "utm-user@example.com",
        "message" => "Hi from LinkedIn"
      }
    })
    |> render_submit()

    _drain = :sys.get_state(view.pid)

    [meeting] = Repo.all_by(MeetingSchema, attendee_email: "utm-user@example.com")

    assert meeting.utm_source == "linkedin"
    assert meeting.utm_medium == "social"
    assert meeting.utm_campaign == "spring"
    assert meeting.tracking_params == %{"ref" => "newsletter"}

    # The cookieless join key is captured at mount and persisted on the booking,
    # letting analytics join this meeting back to its page-view for conversion.
    assert meeting.visitor_hash =~ ~r/^[0-9a-f]{64}$/
  end

  @tag :capture_log
  test "the site that sent the visitor is stored on the created meeting", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    conn =
      conn
      |> put_req_header("user-agent", "Mozilla/5.0 (Macintosh) Chrome/126.0.0.0")
      |> put_req_header("referer", "https://news.example.org/issues/42?reader=7")

    view = navigate_to_booking_form_with_tracking(conn, profile, meeting_type, %{})

    view
    |> form("form[phx-submit='submit']", %{
      "booking" => %{
        "name" => "Referred User",
        "email" => "referred-user@example.com",
        "message" => "Read about you"
      }
    })
    |> render_submit()

    _drain = :sys.get_state(view.pid)

    [meeting] = Repo.all_by(MeetingSchema, attendee_email: "referred-user@example.com")

    assert meeting.referrer_host == "news.example.org"
  end

  @tag :capture_log
  test "an ad click identifier on the landing URL is stored as its network, never itself", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    conn = put_req_header(conn, "user-agent", "Mozilla/5.0 (Macintosh) Chrome/126.0.0.0")

    view =
      navigate_to_booking_form_with_tracking(conn, profile, meeting_type, %{
        "utm_source" => "x",
        "gclid" => "Cj0KCQjw-click-id",
        "mc_eid" => "subscriber-id"
      })

    view
    |> form("form[phx-submit='submit']", %{
      "booking" => %{
        "name" => "Ad Click User",
        "email" => "ad-click-user@example.com",
        "message" => "Found you through an ad"
      }
    })
    |> render_submit()

    _drain = :sys.get_state(view.pid)

    [meeting] = Repo.all_by(MeetingSchema, attendee_email: "ad-click-user@example.com")

    assert meeting.utm_source == "x"
    assert meeting.tracking_params == %{"ad_network" => "google"}
  end

  @tag :capture_log
  test "no UTM or tracking params are persisted when booking analytics is disabled", %{
    conn: conn,
    profile: profile,
    meeting_type: meeting_type
  } do
    with_scoped_config(:tymeslot, :booking_analytics_enabled, false)

    conn = put_req_header(conn, "user-agent", "Mozilla/5.0 (Macintosh) Chrome/126.0.0.0")

    view = navigate_to_booking_form_with_tracking(conn, profile, meeting_type)

    view
    |> form("form[phx-submit='submit']", %{
      "booking" => %{
        "name" => "No UTM User",
        "email" => "no-utm-user@example.com",
        "message" => "Hi from a campaign"
      }
    })
    |> render_submit()

    _drain = :sys.get_state(view.pid)

    [meeting] = Repo.all_by(MeetingSchema, attendee_email: "no-utm-user@example.com")

    assert is_nil(meeting.utm_source)
    assert is_nil(meeting.utm_medium)
    assert is_nil(meeting.utm_campaign)
    assert meeting.tracking_params == %{}
    # Feature off → no visitor hash captured or persisted.
    assert is_nil(meeting.visitor_hash)
  end

  # Mirrors `Tymeslot.BookingTestHelpers.navigate_to_booking_form/3` but
  # lands on the schedule URL with UTM params attached. We can't use the
  # shared helper directly because it visits `/:username` (the overview
  # page) — the public scheduling entry where a campaign link lives is
  # `/:username/:slug`, which lets us pin the URL the booker actually
  # arrives on.
  @campaign_query %{
    "utm_source" => "linkedin",
    "utm_medium" => "social",
    "utm_campaign" => "spring",
    "ref" => "newsletter"
  }

  defp navigate_to_booking_form_with_tracking(
         conn,
         profile,
         meeting_type,
         landing_query \\ @campaign_query
       ) do
    timezone = profile.timezone
    slug = Slugs.effective_slug(meeting_type)

    # Drive the landing URL the way a campaign would: only UTM and
    # attribution params, no scheduling-internal query string. The
    # LiveView falls back to the profile timezone when no `?timezone=`
    # is provided.
    query = URI.encode_query(landing_query)

    {:ok, view, _html} = live(conn, "/#{profile.username}/#{slug}?#{query}")

    today = timezone |> DateTime.now!() |> DateTime.to_date()
    target_date = Date.add(today, 1)
    date_str = Date.to_string(target_date)

    BookingTestHelpers.show_month(view, target_date)

    wait_until(fn ->
      has_element?(view, "button.calendar-day[phx-value-date='#{date_str}']:not([disabled])")
    end)

    view |> element("button.calendar-day[phx-value-date='#{date_str}']") |> render_click()

    wait_until(fn -> has_element?(view, "button[data-testid='time-slot']") end)

    slot =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.attribute("button[data-testid='time-slot']", "phx-value-time")
      |> List.first() ||
        flunk("Expected at least one available time slot button after selecting a date")

    view |> element("button[data-testid='time-slot'][phx-value-time='#{slot}']") |> render_click()
    view |> element("button[phx-click='next_step']") |> render_click()

    view
  end
end
