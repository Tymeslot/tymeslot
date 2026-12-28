defmodule TymeslotWeb.E2E.DashboardTourTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.AnnouncementsMidCtaTestCatalog
  alias Tymeslot.Repo

  @moduletag :e2e
  @moduletag :onboarding
  @moduletag sync: :browser

  # The tour overlay only mounts when the viewport is at least 1024px wide
  # (matched by the DashboardTour JS hook). On narrower viewports the hook
  # pushes `tour:viewport-too-small`, which dismisses the overlay *without*
  # marking the user seen, so a mobile visitor still gets the tour the next
  # time they open the dashboard on a large enough screen. The first two tests
  # exercise that branching end-to-end in a real browser.

  test "desktop viewport: tour appears, Next advances the step, Skip dismisses", %{conn: conn} do
    conn = resize_window(conn, 1280, 800)

    {conn, user} =
      log_in_via_browser(conn, %{dashboard_tour_seen_at: nil})

    conn
    |> assert_has("#dashboard-tour")
    |> assert_has("#dashboard-tour[data-step-index='0']")
    |> click("#dashboard-tour button", "Next")
    |> assert_has("#dashboard-tour[data-step-index='1']")
    |> click("#dashboard-tour button", "Skip")
    |> refute_attached("#dashboard-tour")

    assert %DateTime{} = Repo.reload!(user).dashboard_tour_seen_at
  end

  test "mobile viewport: hook reports too small, overlay is dismissed without marking seen", %{
    conn: conn
  } do
    conn = resize_window(conn, 390, 844)

    {conn, user} =
      log_in_via_browser(conn, %{dashboard_tour_seen_at: nil})

    # The tour briefly renders on the initial LiveView response (the server
    # doesn't know the viewport yet) and is removed once the hook fires
    # `tour:viewport-too-small`. Below 1024px the overlay is also hidden in CSS,
    # so asserting on *visibility* would pass even if the hook never ran:
    # refute_attached/2 waits for it to actually leave the DOM.
    refute_attached(conn, "#dashboard-tour")

    # The seen flag is intentionally NOT persisted on a too-small viewport, so
    # the user still gets the tour on their next desktop visit.
    assert is_nil(Repo.reload!(user).dashboard_tour_seen_at)
  end

  @tag app_config: [tymeslot: [announcement_catalogs: [AnnouncementsMidCtaTestCatalog]]]
  test "opening behind an announcement, the card takes the focus once that is closed",
       %{conn: conn} do
    {conn, _user} =
      log_in_via_browser(conn, %{
        dashboard_tour_seen_at: nil,
        inserted_at: ~N[2025-12-01 00:00:00]
      })

    conn
    |> assert_has("#dashboard-tour[data-step='welcome']")
    |> assert_has("#announcement-modal :focus")
    |> press_key("Escape")
    |> refute_has("#announcement-modal-next")
    |> assert_has("#dashboard-tour .dashboard-tour__tooltip:focus")
  end

  # Only a browser moves focus. Where it is gets asserted with a `:focus`
  # query, which `assert_has` retries.
  describe "by keyboard" do
    @card "#dashboard-tour .dashboard-tour__tooltip"

    setup %{conn: conn} do
      {conn, user} = log_in_via_browser(conn, %{dashboard_tour_seen_at: nil})
      %{conn: conn, user: user}
    end

    test "the whole tour can be walked, and ends on the page's heading", %{conn: conn} do
      conn =
        conn
        |> assert_step("welcome")
        # Skip, then Next: the first step has no Back.
        |> press_keys(["Tab", "Tab", "Enter"])

      conn =
        for step <- ["sidebar_nav", "quick_actions", "user_menu"], reduce: conn do
          conn -> conn |> assert_step(step) |> press_keys(["Tab", "Tab", "Tab", "Enter"])
        end

      conn
      |> assert_step("done")
      # Back and on again, then Finish.
      |> press_keys(["Tab", "Tab", "Enter"])
      |> assert_step("user_menu")
      |> press_keys(["Tab", "Tab", "Tab", "Enter"])
      |> assert_step("done")
      |> press_keys(["Tab", "Tab", "Tab", "Enter"])
      |> assert_has("h1:focus")
      |> refute_attached("#dashboard-tour")
      |> assert_has("h1:focus")
    end

    test "Escape closes the tour, but only once nothing else is open", %{conn: conn, user: user} do
      conn
      |> assert_step("welcome")
      |> press("#user-menu > button", "Enter")
      |> assert_has("#user-menu-panel")
      |> press_key("Escape")
      |> refute_attached("#user-menu-panel")
      # A closed tour stays in the page while it fades, but can't move on.
      |> click("#dashboard-tour button", "Next")
      |> assert_step("sidebar_nav")
      |> press_key("Control+k")
      |> assert_has("#calendar-command-input:focus")
      |> press_key("Escape")
      |> refute_has("#calendar-command-input")
      |> click("#dashboard-tour button", "Next")
      |> assert_step("quick_actions")
      |> press_key("Escape")
      |> refute_attached("#dashboard-tour")
      # Where the focus was before the card had it.
      |> assert_has("#user-menu > button:focus")

      assert %DateTime{} = Repo.reload!(user).dashboard_tour_seen_at
    end

    test "closing the checklist the tour points at moves both on to the next step",
         %{conn: conn} do
      conn
      |> assert_step("welcome")
      |> press_keys(["Tab", "Tab", "Enter"])
      |> assert_step("sidebar_nav")
      |> press_keys(["Tab", "Tab", "Tab", "Enter"])
      |> assert_step("quick_actions")
      |> click("[data-testid='onboarding-checklist'] button[phx-click='onboarding:dismiss']")
      |> assert_step("user_menu")
      |> press_keys(["Tab", "Tab", "Enter"])
      |> assert_step("sidebar_nav")
    end

    # The step is showing and its card has the focus.
    defp assert_step(conn, step) do
      conn
      |> assert_has("#dashboard-tour[data-step='#{step}']")
      |> assert_has("#{@card}:focus")
    end

    defp press_keys(conn, keys), do: Enum.reduce(keys, conn, &press_key(&2, &1))
  end
end
