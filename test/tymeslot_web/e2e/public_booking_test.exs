defmodule TymeslotWeb.E2E.PublicBookingTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles
  alias TymeslotWeb.E2E.BookerSteps
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :e2e
  @moduletag :bookings
  @moduletag sync: :browser

  @time "[data-fact='time']:not([disabled])"

  # Waits for the first visible time to hold still for five frames (the
  # page may still be scrolling after the day's click), brings it into the
  # middle of the view without animating, and returns a point on its bottom
  # pixel row and its `data-value`; `null` if it never holds still.
  @rest_point_js """
  const selector = arguments[0];
  const time = () => [...document.querySelectorAll(selector)].find(el => el.checkVisibility());
  return new Promise(resolve => {
    let last = null, still = 0, frames = 120;
    const settle = () => {
      const el = time();
      const top = el ? el.getBoundingClientRect().top : null;
      still = top !== null && top === last ? still + 1 : 0;
      last = top;
      if (still >= 5) {
        el.scrollIntoView({block: 'center', behavior: 'instant'});
        const rect = el.getBoundingClientRect();
        resolve([rect.left + rect.width / 2, rect.bottom - 0.5, el.dataset.value]);
      } else if (--frames > 0) {
        requestAnimationFrame(settle);
      } else {
        resolve(null);
      }
    };
    requestAnimationFrame(settle);
  });
  """

  # The distinct tops the time with the given value is drawn at over twenty
  # frames, looked up afresh on each, so a re-rendered time is measured where
  # it is drawn; `null` for a frame it is missing from the page.
  @tops_over_frames_js """
  const selector = `[data-fact='time'][data-value='${arguments[0]}']`;
  const tops = new Set();
  return new Promise(resolve => {
    let frames = 20;
    const sample = () => {
      const el = [...document.querySelectorAll(selector)].find(el => el.checkVisibility());
      tops.add(el ? el.getBoundingClientRect().top : null);
      if (--frames > 0) requestAnimationFrame(sample); else resolve([...tops]);
    };
    requestAnimationFrame(sample);
  });
  """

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

    slug = Slugs.effective_slug(meeting_type)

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

  # A time that moved on hover would leave a pointer resting on its bottom
  # edge, lose the hover, drop back under it and shiver for as long as it
  # rests there.
  test "a time holds still under a pointer resting on its edge, on every theme", %{conn: conn} do
    user = create_onboarded_user()
    profile = Profiles.get_profile(user.id)
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Discovery Call",
        duration_minutes: 30,
        is_active: true
      })

    for theme <- ThemeTestMatrix.all(), reduce: conn do
      acc ->
        acc =
          acc
          |> visit("/#{profile.username}/#{Slugs.effective_slug(meeting_type)}?theme=#{theme.id}")
          |> wait_for_live()
          |> BookerSteps.pick_first_visible_day()
          |> assert_has(@time)

        point = evaluate_script(acc, @rest_point_js, [@time])
        assert point, "#{theme.name}: the first time never held still after the day was picked"

        [x, y, value] = point
        acc = mouse_move(acc, {x, y})

        tops = evaluate_script(acc, @tops_over_frames_js, [value])

        refute nil in tops,
               "#{theme.name}: the time under a resting pointer left the page, tops #{inspect(tops)}"

        assert length(tops) == 1,
               "#{theme.name}: a time under a resting pointer was drawn at tops #{inspect(tops)}"

        acc
    end
  end
end
