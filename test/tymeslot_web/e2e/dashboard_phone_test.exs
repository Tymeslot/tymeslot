defmodule TymeslotWeb.E2E.DashboardPhoneTest do
  @moduledoc """
  The dashboard on the narrowest phone the design system targets (320px):
  every section the sidebar links to fits the screen with nothing past its
  right edge, and the off-canvas sidebar opens from the menu button, takes
  the host to a section and closes, by a link, by its close button and by
  Escape.

  The calendar and meeting settings have phone checks of their own
  (`CalendarPhoneTest`, `CreateEventTypeTest`), but through
  `E2EHelpers.assert_no_horizontal_overflow/2`; this test measures every
  section with the same `E2EHelpers.overflow_culprits/1`, so they are listed
  here too. Account settings is not in the sidebar and has no shell
  (`AccountSettingsTest` covers it). The account
  holds a little of everything a section lists (a meeting type, a calendar,
  a video integration, an upcoming meeting, a poll, a venue, a webhook), so
  the sections are measured with their rows drawn, not only their empty
  states.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.Profiles
  alias Tymeslot.TestHelpers.Eventually

  @moduletag :e2e
  @moduletag :dashboard
  @moduletag sync: :browser

  @width 320
  @height 844

  # Every section the sidebar links to, by the path its nav link patches to.
  @sections [
    {"overview", "/dashboard/overview"},
    {"calendar", "/dashboard"},
    {"meetings", "/dashboard/meetings"},
    {"analytics", "/dashboard/analytics"},
    {"meeting settings", "/dashboard/meeting-settings"},
    {"locations", "/dashboard/locations"},
    {"availability", "/dashboard/availability"},
    {"polls", "/dashboard/polls"},
    {"booking pages", "/dashboard/pages"},
    {"languages", "/dashboard/languages"},
    {"integrations", "/dashboard/integrations"},
    {"embed", "/dashboard/embed"},
    {"settings", "/dashboard/settings"},
    {"automation", "/dashboard/automation"}
  ]

  # Sub-pixel layout can put a rect one px over.
  @tolerance 1

  test "every dashboard section fits a 320px screen", %{conn: conn} do
    {conn, user} = log_in_at_phone_width(conn)
    seed_rows(user)

    # Each section is loaded afresh at this width (rather than patched to),
    # so nothing is measured mid-transition from the previous layout. Every
    # section is measured before failing, so one run names them all.
    overflowing =
      Enum.flat_map(@sections, fn {name, path} ->
        case section_overflow(conn, path) do
          [] -> []
          culprits -> ["#{name} (#{path}):\n" <> Enum.map_join(culprits, "\n", &"    - #{&1}")]
        end
      end)

    assert overflowing == [],
           "Horizontal overflow at #{@width}px:\n\n  " <> Enum.join(overflowing, "\n  ")
  end

  test "the embed page's security tab, with a domain allowed, fits a 320px screen",
       %{conn: conn} do
    {conn, user} = log_in_at_phone_width(conn)

    # One allowed domain draws "Disable All Embedding" beside "Add Domain".
    {:ok, _profile} =
      user.id |> Profiles.get_profile() |> Profiles.update_allowed_embed_domains(["example.com"])

    conn
    |> visit("/dashboard/embed")
    |> wait_for_dashboard()
    |> click("#embed-settings-tabs-tab-security")
    |> assert_has("button", text: "Disable All Embedding")
    |> assert_no_horizontal_overflow("the embed security tab at #{@width}px")
  end

  test "the mobile sidebar opens, navigates to a section and closes", %{conn: conn} do
    {conn, _user} = log_in_at_phone_width(conn)

    conn =
      conn
      |> visit("/dashboard/overview")
      |> wait_for_dashboard()
      |> assert_sidebar_closed()
      |> open_sidebar()

    # Open, the drawer lies wholly on screen, with the backdrop beside it.
    assert sidebar_rect(conn)["right"] <= @width + @tolerance
    assert overflow_culprits(conn) == []

    # A nav link takes the host to its section and the drawer closes behind
    # it, without the focus being handed back to the menu button.
    conn =
      conn
      |> click("#dashboard-sidebar a[href='/dashboard/availability']")
      |> assert_attached(
        "#dashboard-sidebar a[href='/dashboard/availability'][aria-current='page']"
      )
      |> assert_sidebar_closed()
      |> assert_path("/dashboard/availability")

    # The close button, then Escape: both close the drawer and hand the focus
    # back to the menu button that opened it.
    conn
    |> open_sidebar()
    |> click("#dashboard-sidebar button[aria-label='Close sidebar']")
    |> assert_sidebar_closed()
    |> assert_focus_on_toggle()
    |> open_sidebar()
    |> press_key("Escape")
    |> assert_sidebar_closed()
    |> assert_focus_on_toggle()
  end

  # ── Setup ──────────────────────────────────────────────────────────────

  defp log_in_at_phone_width(conn) do
    conn
    |> resize_window(@width, @height)
    |> log_in_via_browser(%{dashboard_tour_seen_at: DateTime.utc_now(:second)})
  end

  defp seed_rows(user) do
    insert(:calendar_integration, user: user, user_id: user.id)
    insert(:video_integration, user: user, user_id: user.id)
    insert(:future_meeting, organizer_user: user, organizer_user_id: user.id)
    insert(:poll, user: user, user_id: user.id, title: "Quarterly planning with the whole team")
    insert(:venue, user: user, user_id: user.id, name: "Riverside office, second floor")
    insert(:webhook, user: user, user_id: user.id)
  end

  # ── Sections ───────────────────────────────────────────────────────────

  # Loads `path` and returns what overflows it. The section has rendered once
  # its own nav link is the current one (the sidebar is closed at this width,
  # so the link is looked for whether shown or not) and the LiveView has
  # connected.
  defp section_overflow(conn, path) do
    conn
    |> visit(path)
    |> wait_for_dashboard()
    |> assert_attached("#dashboard-sidebar a[href='#{path}'][aria-current='page']")
    |> overflow_culprits()
  end

  # ── Sidebar ────────────────────────────────────────────────────────────

  # Opens the drawer and waits for its slide-in to finish, so a click that
  # follows lands where the link is drawn rather than where it was mid-slide.
  defp open_sidebar(conn) do
    conn =
      conn
      |> click("#dashboard-sidebar-toggle[aria-expanded='false']")
      |> assert_has("#dashboard-sidebar.dashboard-sidebar-open")
      |> assert_has("#dashboard-sidebar-toggle[aria-expanded='true']")
      |> assert_has("#dashboard-sidebar-overlay:not(.hidden)")

    Eventually.eventually(fn -> abs(sidebar_rect(conn)["left"]) <= @tolerance end,
      timeout: 3_000,
      message: "the sidebar did not finish sliding in"
    )

    conn
  end

  # Closed: the class gone, the backdrop hidden, the toggle collapsed, and the
  # drawer slid off screen to the left once its transition has run.
  defp assert_sidebar_closed(conn) do
    conn =
      conn
      |> assert_attached("#dashboard-sidebar:not(.dashboard-sidebar-open)")
      |> assert_attached("#dashboard-sidebar-overlay.hidden")
      |> assert_has("#dashboard-sidebar-toggle[aria-expanded='false']")

    Eventually.eventually(fn -> sidebar_rect(conn)["right"] <= @tolerance end,
      timeout: 3_000,
      message: "the sidebar did not finish sliding out"
    )

    conn
  end

  defp assert_focus_on_toggle(conn) do
    Eventually.eventually(
      fn ->
        evaluate_script(
          conn,
          "return document.activeElement && document.activeElement.id === 'dashboard-sidebar-toggle';"
        )
      end,
      timeout: 3_000,
      message: "the focus did not return to the menu button"
    )

    conn
  end

  defp sidebar_rect(conn) do
    evaluate_script(conn, """
    const rect = document.getElementById("dashboard-sidebar").getBoundingClientRect();
    return {left: rect.left, right: rect.right};
    """)
  end
end
