defmodule TymeslotWeb.E2E.DesktopRemindersTest do
  @moduledoc """
  Desktop notifications on the calendar, in a real browser: the display
  options' switch asks the browser for permission inside the click and is
  saved on only once the browser allows it; a refusal leaves it off and
  says why; a preference saved on before the browser was asked offers
  "Allow notifications", which asks; and with permission granted a reminder
  fires for a meeting about to start, with its title and when it starts,
  and not for one hours away.

  Only a browser runs the `DesktopReminderPermission` and `DesktopReminders`
  hooks, and the permission they read and request is the browser's own:
  the context starts with nothing granted, so `Notification.permission`
  reads "default", and a test that needs it allowed grants `notifications`
  to the context (`grant_permissions/2`, or the `browser_context_opts` tag).
  Playwright cannot click a permission prompt, so the organiser's Allow is
  given to the context just before the click that asks; the request then
  resolves "granted", as it does once they allow. With nothing granted,
  headless Chromium answers the prompt itself with a block: the request
  resolves "denied" and the permission stays denied, which is the refusal
  these tests check.

  This module runs Chromium's new headless mode (the full `chromium`
  channel, in a browser of its own) rather than the suite's headless shell.
  The shell reports `Notification.permission` as "denied" whatever has been
  granted and answers an unanswered request with "default", so in it the
  hooks could never see a grant and a refusal would read as a dismissal.

  Headless Chromium shows no notification to inspect, so `Notification` is
  wrapped before the page's scripts run, by a subclass that records each
  notification it constructs and counts permission requests while handing
  both on to the browser. The reminder hook checks its feed when it
  mounts, looking back 90 seconds, so a reminder whose time has just come
  fires at once and no clock needs driving.
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :calendar
  @moduletag browser_pool: false, browser_launch_opts: [channel: "chromium"]
  @moduletag sync: :browser

  import Tymeslot.TestHelpers.Eventually

  alias PhoenixTest.Playwright.Config
  alias PlaywrightEx.BrowserContext
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar.CalendarPreferencesQueries
  alias Tymeslot.Profiles
  alias Tymeslot.TestMocks

  # Records what the hooks do with the browser's Notification API: each
  # notification constructed, and each permission request. Both still go to
  # the browser, which decides the answer.
  @recorder """
  (() => {
    if (typeof Notification === 'undefined') return;
    const Browser = Notification;
    window.__notifications = [];
    window.__permissionRequests = 0;
    class RecordingNotification extends Browser {
      constructor(title, options = {}) {
        super(title, options);
        window.__notifications.push({ title, body: options.body, tag: options.tag });
      }
    }
    RecordingNotification.requestPermission = (...args) => {
      window.__permissionRequests += 1;
      return Browser.requestPermission(...args);
    };
    window.Notification = RecordingNotification;
  })();
  """

  setup do
    TestMocks.stub_no_calendar_events()
    AvailabilityCache.clear_all()
    :ok
  end

  # An organiser in UTC with a 24-hour clock and one Google calendar.
  defp organiser(conn, preferences) do
    {conn, user} =
      log_in_via_browser(conn, %{dashboard_tour_seen_at: DateTime.utc_now(:second)})

    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, _profile} = Profiles.update_timezone(profile, "Etc/UTC")

    {:ok, _prefs} =
      CalendarPreferencesQueries.upsert(user.id, Map.merge(%{time_format: "24h"}, preferences))

    integration =
      insert(:calendar_integration,
        user: user,
        name: "Work account",
        provider: "google",
        is_active: true,
        calendar_list: [%{"id" => "work", "name" => "Work", "selected" => true}]
      )

    {conn, user, integration}
  end

  defp reminded(integration, title, %DateTime{} = start_at, minutes_before) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "google",
      provider_calendar_id: "work",
      summary: title,
      location: "Room 4",
      start_at: start_at,
      end_at: DateTime.add(start_at, 30, :minute),
      all_day: false,
      sync_state: "synced",
      reminders: [%{"method" => "popup", "minutes_before" => minutes_before}]
    )
  end

  # Puts the recorder in place for every page loaded from here on, then
  # opens the calendar.
  defp open_calendar(conn) do
    {:ok, _result} =
      BrowserContext.add_init_script(conn.context_id,
        source: @recorder,
        timeout: Config.global(:timeout)
      )

    conn
    |> resize_window(1280, 800)
    |> visit("/dashboard/calendar")
    |> wait_for_live()
    |> assert_has("#calendar-canvas[aria-busy='false']")
    |> assert_attached("#calendar-reminder-feed")
  end

  defp open_display_options(conn) do
    conn
    |> click("#calendar-display-toggle")
    |> assert_has("#calendar-desktop-reminders")
  end

  defp permission(conn), do: evaluate_script(conn, "return Notification.permission;")

  defp permission_requests(conn),
    do: evaluate_script(conn, "return window.__permissionRequests;")

  defp notifications(conn), do: evaluate_script(conn, "return window.__notifications;")

  defp saved_enabled(user),
    do: CalendarPreferencesQueries.get_or_create(user.id).desktop_reminders_enabled

  test "the switch asks the browser, and saves notifications on once it allows them", %{
    conn: conn
  } do
    {conn, user, _integration} = organiser(conn, %{})

    conn =
      conn
      |> open_calendar()
      |> assert_attached("#calendar-reminder-feed[data-enabled='false']")
      |> open_display_options()
      |> assert_has("#calendar-desktop-reminders[aria-checked='false']")

    assert permission(conn) == "default"
    assert permission_requests(conn) == 0

    conn
    |> grant_permissions(["notifications"])
    |> click("#calendar-desktop-reminders")
    |> assert_has("#calendar-desktop-reminders[aria-checked='true']")
    |> assert_attached("#calendar-reminder-feed[data-enabled='true']")
    |> refute_has("#calendar-desktop-permission-note")

    assert permission_requests(conn) == 1
    eventually(fn -> assert saved_enabled(user) == true end, timeout: 5_000)
  end

  test "a browser that refuses leaves notifications off and says why", %{conn: conn} do
    {conn, user, _integration} = organiser(conn, %{})

    conn =
      conn
      |> open_calendar()
      |> open_display_options()
      |> refute_has("#calendar-desktop-permission-note")
      |> click("#calendar-desktop-reminders")
      |> assert_has("#calendar-desktop-permission-note", text: "Blocked in your browser settings")
      |> assert_has("#calendar-desktop-reminders[aria-checked='false']")
      |> assert_attached("#calendar-reminder-feed[data-enabled='false']")

    assert permission(conn) == "denied"
    assert permission_requests(conn) == 1
    assert saved_enabled(user) == false
  end

  test "notifications saved on before the browser was asked offer Allow notifications", %{
    conn: conn
  } do
    {conn, _user, _integration} = organiser(conn, %{desktop_reminders_enabled: true})

    conn =
      conn
      |> open_calendar()
      |> open_display_options()
      |> assert_has("#calendar-desktop-reminders[aria-checked='true']")
      |> assert_has("#calendar-desktop-permission-note",
        text: "your browser has not allowed them yet"
      )
      |> grant_permissions(["notifications"])
      |> click("#calendar-desktop-permission-note-grant", "Allow notifications")
      |> refute_has("#calendar-desktop-permission-note")
      |> assert_has("#calendar-desktop-reminders[aria-checked='true']")

    assert permission_requests(conn) == 1
  end

  @tag browser_context_opts: [permissions: ["notifications"]]
  test "with permission granted, a reminder fires for a meeting about to start", %{conn: conn} do
    {conn, _user, integration} = organiser(conn, %{desktop_reminders_enabled: true})

    # Its ten-minute reminder came due five seconds ago: the hook's first
    # check looks back 90 seconds (`INITIAL_LOOKBACK_MS`), so the calendar
    # has most of that to mount in.
    soon = DateTime.add(DateTime.utc_now(:second), 595, :second)
    row = reminded(integration, "Design review", soon, 10)
    # Its reminder is hours off.
    reminded(integration, "Board meeting", DateTime.add(soon, 3, :hour), 10)

    day = if DateTime.to_date(soon) == Date.utc_today(), do: "Today", else: "Tomorrow"
    expected_body = "#{day} at #{Calendar.strftime(soon, "%H:%M")} · Room 4"

    conn = open_calendar(conn)

    eventually(fn -> assert notifications(conn) != [] end, timeout: 5_000)

    assert notifications(conn) == [
             %{
               "title" => "Reminder: Design review",
               "body" => expected_body,
               "tag" => "#{row.id}|#{DateTime.to_unix(soon)}|10"
             }
           ]

    assert permission_requests(conn) == 0
  end
end
