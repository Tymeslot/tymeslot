defmodule TymeslotWeb.E2E.CalendarGesturesTest do
  @moduledoc """
  The calendar canvas's pointer, wheel and touch gestures in a real browser:
  a drag on an event's bottom grip resizes it and saves the new end; Ctrl
  with the wheel (a trackpad pinch reports the same) zooms the hours; on a
  phone, a sideways swipe steps the day, a long-press picks an event up and
  moves it, and two fingers spreading over the grid zoom the hours.

  Every gesture is real input, so the browser decides which element it hits,
  which pointer events it fires and where the pointer is captured; the test
  never dispatches the events the hook listens to, nor the LiveView event a
  gesture ends in. The mouse and the wheel go through Playwright's mouse,
  with Ctrl held on the keyboard for the zoom. Fingers go through the
  DevTools protocol's `Input.dispatchTouchEvent` in a touch-enabled context
  (`has_touch`), one touch point for a swipe or a long-press and two for a
  pinch, since Playwright's touchscreen only taps. The browser therefore
  applies the grid's `touch-action` and the hook's cancelled `touchmove`
  as a phone would: a finger it took for a scroll or a page zoom would be
  cancelled, and the gesture would not land. Calendar writes are stubbed at
  the provider boundary (`Tymeslot.CalendarMock`).
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :calendar
  @moduletag sync: :browser

  import Tymeslot.TestHelpers.Eventually

  alias Tymeslot.CalendarMock
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar.CalendarPreferencesQueries
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  # The comfortable density's hour height (assets/js/calendar/time.js).
  @hour_px 52

  # Scrolls the editable block titled `arguments[0]` to the middle of the
  # grid, waits two frames for the scroll to settle (a scroll cancels a
  # touch press), then returns the block's rect, or its grip's when
  # `arguments[1]` names one.
  @settled_rect """
  const [title, grip] = arguments;
  const block = [...document.querySelectorAll('.cal-col .cal-ev[data-editable]')]
    .find((b) => b.textContent.includes(title));
  if (!block) throw new Error(`no editable "${title}" on screen`);
  const target = grip ? block.querySelector(`[data-grip="${grip}"]`) : block;
  if (!target) throw new Error(`no ${grip} grip on "${title}"`);
  block.scrollIntoView({ block: 'center' });
  return new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => {
    const r = target.getBoundingClientRect();
    resolve([r.left + r.width / 2, r.top + r.height / 2]);
  })));
  """

  # A point over the visible time grid of the first day column, centred
  # across the viewport: below the sticky headings, halfway down.
  @grid_point """
  const column = document.querySelector('#calendar-canvas .cal-col');
  const r = column.getBoundingClientRect();
  const scroller = document.querySelector('#calendar-canvas [data-scroll]').getBoundingClientRect();
  return [window.innerWidth / 2, Math.round((Math.max(r.top, scroller.top) + scroller.bottom) / 2)];
  """

  @canvas_left "return document.getElementById('calendar-canvas').getBoundingClientRect().left;"

  setup do
    TestMocks.stub_no_calendar_events()
    AvailabilityCache.clear_all()
    test_pid = self()

    Mox.stub(CalendarMock, :update_event, fn uid, _payload, _context ->
      send(test_pid, {:updated, uid})
      :ok
    end)

    :ok
  end

  # An organiser in UTC with a 24-hour clock and one writable Google calendar.
  defp organiser(conn) do
    {conn, user} =
      log_in_via_browser(conn, %{dashboard_tour_seen_at: DateTime.utc_now(:second)})

    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, _profile} = Profiles.update_timezone(profile, "Etc/UTC")
    {:ok, _prefs} = CalendarPreferencesQueries.upsert(user.id, %{time_format: "24h"})

    integration =
      insert(:calendar_integration,
        user: user,
        name: "Work account",
        provider: "google",
        is_active: true,
        calendar_list: [%{"id" => "work", "name" => "Work", "selected" => true}]
      )

    {conn, integration}
  end

  defp timed(integration, title, %DateTime{} = start_at, minutes) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "google",
      provider_calendar_id: "work",
      summary: title,
      start_at: start_at,
      end_at: DateTime.add(start_at, minutes, :minute),
      all_day: false,
      sync_state: "synced"
    )
  end

  # The Tuesday of next week: two to eight days ahead.
  defp next_tuesday do
    base = Date.add(Date.utc_today(), 7)
    Date.add(base, 2 - Date.day_of_week(base))
  end

  defp open_calendar(conn, {width, height}, query) do
    conn
    |> resize_window(width, height)
    |> visit("/dashboard/calendar#{query}")
    |> wait_for_live()
    |> assert_has("#calendar-canvas[aria-busy='false']")
  end

  defp point(conn, script, args \\ []) do
    [x, y] = evaluate_script(conn, script, args)
    {x, y}
  end

  defp block_height(conn, title) do
    height =
      evaluate_script(
        conn,
        """
        const block = [...document.querySelectorAll('.cal-col .cal-ev')]
          .find((b) => b.textContent.includes(arguments[0]));
        return block ? block.getBoundingClientRect().height : null;
        """,
        [title]
      )

    assert is_number(height), "#{title} is not on screen"
    height
  end

  defp hour_drawn(px), do: "#calendar-canvas .cal-grid[style*='--cal-hour:#{px}px']"

  # Real fingers on the touch screen. Each call lists every finger still
  # down; the browser presses, moves and lifts each by its id, and fires the
  # touch and pointer events a phone would.
  defp touch(conn, type, fingers) do
    points = for {{x, y}, id} <- Enum.with_index(fingers), do: %{x: x, y: y, id: id}
    cdp(conn, "Input.dispatchTouchEvent", %{type: type, touchPoints: points})
  end

  defp url(conn), do: evaluate_script(conn, "return location.href;")

  test "dragging an event's bottom edge resizes it, and the new end is saved", %{conn: conn} do
    {conn, integration} = organiser(conn)
    day = next_tuesday()
    iso = Date.to_iso8601(day)
    row = timed(integration, "Planning", DateTime.new!(day, ~T[10:00:00], "Etc/UTC"), 60)
    uid = row.uid

    conn =
      conn
      |> open_calendar({1280, 800}, "?view=week&date=#{iso}")
      |> assert_has(".cal-col[data-day='#{iso}'] .cal-ev .cal-ev-time", text: "10:00")
      |> assert_has(hour_drawn(@hour_px))

    # Press on the end grip and pull it down one hour, then let the mouse
    # wander sideways off the calendar before letting go, as a hand does: the
    # canvas has captured the pointer, so the move and the release off it
    # still end the drag.
    {x, y} = point(conn, @settled_rect, ["Planning", "end"])
    off_canvas = evaluate_script(conn, @canvas_left) - 20
    assert off_canvas > 0

    conn
    |> mouse_move({x, y})
    |> mouse_down()
    |> mouse_move({x, y + 10})
    |> mouse_move({x, y + @hour_px}, steps: 4)
    |> mouse_move({off_canvas, y + @hour_px}, steps: 4)
    |> mouse_up()
    |> assert_has("#calendar-toast", text: "Now ends at 12:00")
    |> assert_has(".cal-col[data-day='#{iso}'] .cal-ev", text: "12:00")

    assert_receive {:updated, ^uid}, 5_000

    eventually(
      fn ->
        saved = Repo.reload!(row)

        assert {DateTime.truncate(saved.start_at, :second),
                DateTime.truncate(saved.end_at, :second)} ==
                 {DateTime.new!(day, ~T[10:00:00], "Etc/UTC"),
                  DateTime.new!(day, ~T[12:00:00], "Etc/UTC")}
      end,
      timeout: 5_000
    )
  end

  test "Ctrl and the wheel zoom the hours in and out; the wheel alone does not", %{conn: conn} do
    {conn, integration} = organiser(conn)
    day = next_tuesday()
    iso = Date.to_iso8601(day)
    timed(integration, "Standup", DateTime.new!(day, ~T[10:00:00], "Etc/UTC"), 60)

    ctrl_wheel = fn conn, delta_y ->
      with_key_held(conn, "Control", &mouse_wheel(&1, 0, delta_y))
    end

    conn =
      conn
      |> open_calendar({1280, 800}, "?view=week&date=#{iso}")
      |> assert_has(".cal-col[data-day='#{iso}'] .cal-ev", text: "Standup")
      |> assert_has(hour_drawn(@hour_px))
      |> mouse_move("#calendar-canvas [data-scroll]")
      |> mouse_wheel(0, -200)
      |> assert_has(hour_drawn(@hour_px))

    before = block_height(conn, "Standup")

    # 52 * e^(200 * 0.002) is 77.6, drawn as 78 (assets/js/calendar/zoom.js).
    conn =
      conn
      |> ctrl_wheel.(-200)
      |> assert_has(hour_drawn(78))

    zoomed = block_height(conn, "Standup")

    assert zoomed - before > 20,
           "a one-hour event should grow with the hours: #{before}px to #{zoomed}px"

    conn
    |> ctrl_wheel.(200)
    |> assert_has(hour_drawn(@hour_px))
  end

  @tag browser_context_opts: [has_touch: true]
  test "on a phone, a sideways swipe steps to the next day and back", %{conn: conn} do
    {conn, _integration} = organiser(conn)
    day = next_tuesday()
    iso = Date.to_iso8601(day)
    next = Date.to_iso8601(Date.add(day, 1))

    swipe = fn conn, dx ->
      {x, y} = point(conn, @grid_point)

      conn
      |> touch("touchStart", [{x, y}])
      |> touch("touchMove", [{x + dx / 4, y}])
      |> touch("touchMove", [{x + dx / 2, y}])
      |> touch("touchMove", [{x + dx, y}])
      |> touch("touchEnd", [])
    end

    conn =
      conn
      |> open_calendar({390, 844}, "?view=day&date=#{iso}")
      |> assert_has("#calendar-tab-day[aria-current='page']")
      |> assert_has("#calendar-canvas .cal-col[data-day='#{iso}']")
      # A swipe to the left asks for the next day.
      |> swipe.(-120)
      |> assert_has("#calendar-canvas .cal-col[data-day='#{next}']")
      |> refute_has("#calendar-canvas .cal-col[data-day='#{iso}']")

    eventually(fn -> assert url(conn) =~ "date=#{next}" end, timeout: 5_000)

    # And one to the right, the previous.
    conn =
      conn
      |> swipe.(120)
      |> assert_has("#calendar-canvas .cal-col[data-day='#{iso}']")

    eventually(fn -> assert url(conn) =~ "date=#{iso}" end, timeout: 5_000)
  end

  @tag browser_context_opts: [has_touch: true]
  test "on a phone, a long-press picks an event up and a drag moves it", %{conn: conn} do
    {conn, integration} = organiser(conn)
    day = next_tuesday()
    iso = Date.to_iso8601(day)
    row = timed(integration, "Coffee", DateTime.new!(day, ~T[10:00:00], "Etc/UTC"), 60)
    uid = row.uid

    conn =
      conn
      |> open_calendar({390, 844}, "?view=day&date=#{iso}")
      |> assert_has(".cal-col[data-day='#{iso}'] .cal-ev[data-editable]", text: "Coffee")

    {x, y} = point(conn, @settled_rect, ["Coffee", nil])

    conn
    # The finger rests on the block: after the long-press it is picked up.
    |> touch("touchStart", [{x, y}])
    |> assert_has(".cal-ev.is-dragging", text: "Coffee")
    # Then it travels one hour down and is let go.
    |> touch("touchMove", [{x, y + @hour_px / 2}])
    |> touch("touchMove", [{x, y + @hour_px}])
    |> touch("touchEnd", [])
    |> assert_has("#calendar-toast", text: "Moved to")
    |> assert_has("#calendar-toast", text: "11:00")

    assert_receive {:updated, ^uid}, 5_000

    eventually(
      fn ->
        saved = Repo.reload!(row)

        assert {DateTime.truncate(saved.start_at, :second),
                DateTime.truncate(saved.end_at, :second)} ==
                 {DateTime.new!(day, ~T[11:00:00], "Etc/UTC"),
                  DateTime.new!(day, ~T[12:00:00], "Etc/UTC")}
      end,
      timeout: 5_000
    )
  end

  @tag browser_context_opts: [has_touch: true]
  test "on a phone, two fingers spreading over the grid zoom the hours", %{conn: conn} do
    {conn, _integration} = organiser(conn)
    iso = Date.to_iso8601(next_tuesday())

    conn =
      conn
      |> open_calendar({390, 844}, "?view=day&date=#{iso}")
      |> assert_has(hour_drawn(@hour_px))

    {x, mid} = point(conn, @grid_point)

    # Two fingers 80px apart move to 160px apart: twice the hour height. The
    # hook zooms once a frame, so the fingers stay down until it has drawn.
    conn
    |> touch("touchStart", [{x, mid - 40}])
    |> touch("touchStart", [{x, mid - 40}, {x, mid + 40}])
    |> touch("touchMove", [{x, mid - 60}, {x, mid + 60}])
    |> touch("touchMove", [{x, mid - 80}, {x, mid + 80}])
    |> assert_has(hour_drawn(@hour_px * 2))
    |> touch("touchEnd", [])
    |> assert_has(hour_drawn(@hour_px * 2))
  end
end
