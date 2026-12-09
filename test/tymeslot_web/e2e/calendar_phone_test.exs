defmodule TymeslotWeb.E2E.CalendarPhoneTest do
  @moduledoc """
  The calendar on a phone, in a real browser: the phone header, the tabs
  and the + button show instead of the desktop toolbar, nothing scrolls
  sideways, + opens the quick-create sheet and saves an event, a tap on the
  event opens its preview as a bottom sheet, the Month tab marks the day and
  lists the event under the grid, and the Agenda tab lists it.

  Only a browser sees the CSS that chooses the phone chrome and turns the
  popovers into sheets, so this is the one test of that layer. The calendar
  write is stubbed at the provider boundary (`Tymeslot.CalendarMock`).
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :calendar
  @moduletag sync: :browser

  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.Calendar.CalendarPreferencesQueries
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.TestMocks

  setup do
    TestMocks.stub_no_calendar_events()

    Mox.stub(CalendarMock, :create_event, fn event_data, _context ->
      {:ok, CreatedEvent.new(event_data.uid, provider_event_id: "g-" <> event_data.uid)}
    end)

    :ok
  end

  # An organiser with one writable Google calendar.
  defp organiser(conn) do
    {conn, user} = log_in_via_browser(conn)

    {:ok, _prefs} =
      CalendarPreferencesQueries.upsert(user.id, %{time_format: "24h"})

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

  # A bottom sheet spans the viewport's width and sits on its bottom edge.
  # It slides in, so it is measured once the transitions on it and on its
  # ancestors have finished.
  defp assert_bottom_sheet(conn, selector) do
    [left, right, bottom, width, height] =
      evaluate_script(
        conn,
        """
        const el = document.querySelector(arguments[0]);
        const running = [];
        for (let node = el; node; node = node.parentElement) running.push(...node.getAnimations());
        const finite = running.filter((a) => a.effect?.getComputedTiming().iterations !== Infinity);
        return Promise.all(finite.map((a) => a.finished.catch(() => null))).then(() => {
          const r = el.getBoundingClientRect();
          return [r.left, r.right, r.bottom, window.innerWidth, window.innerHeight];
        });
        """,
        [selector]
      )

    assert left <= 1 and right >= width - 1,
           "#{selector} is not full width: #{left} to #{right} of #{width}"

    assert abs(bottom - height) <= 1,
           "#{selector} does not sit on the bottom edge: #{bottom} of #{height}"

    conn
  end

  # A toast never sits under the + button, and its Undo stays a touch target
  # inside the toast and the viewport. Boxes are compared in the viewport;
  # the script returns what is wrong, so an empty list is the pass.
  defp assert_toast_clear_of_fab(conn) do
    problems =
      evaluate_script(
        conn,
        """
        const box = (selector) => {
          const el = document.querySelector(selector);
          if (!el) return null;
          const r = el.getBoundingClientRect();
          return { l: r.left, t: r.top, r: r.right, b: r.bottom };
        };
        const toast = box("#calendar-toast"), fab = box("#calendar-fab"), undo = box("#calendar-undo");
        if (!toast || !fab || !undo) return ["the toast, the + button and Undo should all be on screen"];
        const problems = [];
        if (toast.r > fab.l && toast.l < fab.r && toast.b > fab.t && toast.t < fab.b)
          problems.push("the toast overlaps the + button");
        if (undo.r - undo.l < 44 || undo.b - undo.t < 44) problems.push("Undo is smaller than 44px");
        if (undo.l < toast.l || undo.r > toast.r || undo.t < toast.t || undo.b > toast.b)
          problems.push("Undo falls outside the toast");
        if (toast.l < 0 || toast.r > window.innerWidth) problems.push("the toast runs off the screen");
        return problems;
        """
      )

    assert problems == [], Enum.join(problems, "; ")

    conn
  end

  # A busy month cell carries dots (`.cal-month-dot`, Task 2); a quiet one none.
  defp assert_marked(conn, busy, quiet) do
    [busy_count, quiet_count] =
      evaluate_script(
        conn,
        """
        const count = (iso) => document.querySelectorAll(`button[data-month-day="${iso}"] .cal-month-dot`).length;
        return [count(arguments[0]), count(arguments[1])];
        """,
        [busy, quiet]
      )

    assert busy_count > 0 and quiet_count == 0,
           "#{busy} should carry dots and #{quiet} none (#{busy_count} vs #{quiet_count})"

    conn
  end

  test "on a phone, + adds an event that opens as a sheet and shows in month and agenda", %{
    conn: conn
  } do
    # Ten days past this month's end: always ahead, and with the day, the day
    # after and the one after that in the same month (a tap on the next day
    # must not move the month grid).
    day = Date.utc_today() |> Date.end_of_month() |> Date.add(10)
    iso = Date.to_iso8601(day)
    next = Date.to_iso8601(Date.add(day, 1))
    after_next = Date.to_iso8601(Date.add(day, 2))

    {conn, _integration} = organiser(conn)

    conn
    |> resize_window(390, 844)
    |> visit("/dashboard/calendar?view=day&date=#{iso}")
    |> wait_for_live()
    |> assert_has("#calendar-canvas[aria-busy='false']")
    # The phone chrome, not the desktop toolbar.
    |> assert_has("#calendar-phone-header")
    |> assert_has("#calendar-tabs")
    |> assert_has("#calendar-fab")
    |> refute_has("#calendar-toolbar")
    |> assert_has("#calendar-tab-day[aria-current='page']")
    |> assert_no_horizontal_overflow("calendar, Day view at 390px")
    # + opens quick create as a sheet; a title and Save create the event.
    |> click("#calendar-fab")
    |> assert_has("#calendar-quick-create.is-sheet")
    |> assert_bottom_sheet("#calendar-quick-create")
    |> fill_field("#calendar-qc-field", "Dentist")
    |> click("#calendar-quick-create [data-qc-save]")
    |> assert_has("#calendar-toast", text: "Added")
    |> assert_has("#calendar-undo")
    |> assert_toast_clear_of_fab()
    |> assert_has(".cal-col .cal-ev", text: "Dentist")
    # A tap on it opens the preview as a bottom sheet.
    |> click(".cal-col .cal-ev", "Dentist")
    |> assert_has("#calendar-preview", text: "Dentist")
    |> assert_bottom_sheet("#calendar-preview")
    |> press_key("Escape")
    |> refute_has("#calendar-preview")
    # Month: the selected day's agenda lists it under the grid.
    |> click("#calendar-tab-month")
    |> assert_has("#calendar-tab-month[aria-current='page']")
    |> assert_has("button[data-month-day]", count: 42)
    |> assert_has("#calendar-canvas [data-event-id]", text: "Dentist")
    |> assert_no_horizontal_overflow("calendar, Month view at 390px")
    # Select the next day, so the event's day is an ordinary cell: it has dots.
    |> click("button[data-month-day='#{next}']")
    |> refute_has("#calendar-canvas [data-event-id]", text: "Dentist")
    |> assert_marked(iso, after_next)
    |> click("button[data-month-day='#{iso}']")
    |> assert_has("#calendar-canvas [data-event-id]", text: "Dentist")
    # Agenda from that day lists it.
    |> click("#calendar-tab-agenda")
    |> assert_has("#calendar-tab-agenda[aria-current='page']")
    |> assert_has("#calendar-canvas [data-event-id]", text: "Dentist")
    |> assert_no_horizontal_overflow("calendar, Agenda view at 390px")
  end

  test "the phone calendar fits the narrowest supported viewport in every tab", %{conn: conn} do
    {conn, _integration} = organiser(conn)

    conn =
      conn
      |> resize_to_mobile()
      |> visit("/dashboard/calendar")
      |> wait_for_live()
      |> assert_has("#calendar-canvas[aria-busy='false']")
      # The stored default is a week, which a phone shows as 3 days.
      |> assert_has("#calendar-tab-three_day[aria-current='page']")
      |> assert_has("#calendar-canvas[data-view='three_day']")
      |> assert_no_horizontal_overflow("calendar, 3 days at 320px")

    # Each tab waits for what only its own view draws.
    for {tab, drawn, opts} <- [
          {"agenda", "#calendar-canvas .cal-agenda", []},
          {"day", "#calendar-canvas .cal-col", []},
          {"month", "button[data-month-day]", [count: 42]}
        ] do
      conn
      |> click("#calendar-tab-#{tab}")
      |> assert_has("#calendar-tab-#{tab}[aria-current='page']")
      |> assert_has("#calendar-canvas[aria-busy='false']")
      |> assert_has(drawn, opts)
      |> assert_no_horizontal_overflow("calendar, #{tab} at 320px")
    end
  end

  test "the agenda loads further weeks as it is scrolled, and the Calendars sheet is a bottom sheet",
       %{conn: conn} do
    {conn, integration} = organiser(conn)
    # Past the first window (eight weeks ahead), inside the next chunk.
    far = Date.add(Date.utc_today(), 70)

    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "google",
      provider_calendar_id: "work",
      summary: "Far trip",
      start_at: DateTime.new!(far, ~T[10:00:00], "Etc/UTC"),
      end_at: DateTime.new!(far, ~T[11:00:00], "Etc/UTC"),
      all_day: false,
      sync_state: "synced"
    )

    conn
    |> resize_window(390, 844)
    |> visit("/dashboard/calendar?view=agenda")
    |> wait_for_live()
    |> assert_has("#calendar-canvas[aria-busy='false']")
    |> assert_has("#calendar-canvas .cal-agenda")
    |> execute_script("""
    const scroller = document.querySelector('#calendar-canvas [data-view-scroll]');
    scroller.scrollTop = scroller.scrollHeight;
    """)
    |> assert_has("#calendar-canvas [data-event-id]", text: "Far trip")
    |> click("#calendar-phone-calendars")
    |> assert_has("#calendar-calendars-sheet[style*='display: flex']")
    |> assert_bottom_sheet("#calendar-calendars-sheet .modal-content")
  end
end
