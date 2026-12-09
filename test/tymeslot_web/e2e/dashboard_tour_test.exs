defmodule TymeslotWeb.E2E.DashboardTourTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.Repo

  @moduletag :e2e
  @moduletag :onboarding
  @moduletag sync: :browser

  # The tour overlay only mounts when the viewport is at least 1024px wide
  # (matched by the DashboardTour JS hook). On narrower viewports the hook
  # pushes `tour:viewport-too-small`, which dismisses the overlay *without*
  # marking the user seen, so a mobile visitor still gets the tour the next
  # time they open the dashboard on a large enough screen. These two scenarios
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
end
