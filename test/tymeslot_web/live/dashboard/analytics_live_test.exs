defmodule TymeslotWeb.Dashboard.AnalyticsLiveTest do
  use TymeslotWeb.LiveCase, async: true

  @moduletag :analytics
  @moduletag :live

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Analytics.EventQueries
  alias Tymeslot.AppEnv
  alias Tymeslot.CalendarGrid
  alias Tymeslot.Repo

  setup %{conn: conn} do
    setup_dashboard_user(%{conn: conn})
  end

  describe "when booking analytics is disabled" do
    setup do
      with_scoped_config(:tymeslot, :booking_analytics_enabled, false)
    end

    test "redirects away from the analytics dashboard", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               live(conn, ~p"/dashboard/analytics")
    end
  end

  describe "page rendering" do
    test "titles the page as the analytics section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert page_title(view) =~ "Analytics - Dashboard"
    end

    test "shows the refresh time on the organiser's 12-hour clock", %{conn: conn, user: user} do
      {:ok, _prefs} = CalendarGrid.save_preferences(user.id, %{time_format: "12h"})
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert render(view) =~ ~r/Updated \d{1,2}:\d{2} (AM|PM)/
    end

    test "shows the refresh time on the organiser's 24-hour clock", %{conn: conn, user: user} do
      {:ok, _prefs} = CalendarGrid.save_preferences(user.id, %{time_format: "24h"})
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      html = render(view)
      assert html =~ ~r/Updated \d{2}:\d{2}\s*</
      refute html =~ ~r/Updated [^<]*(AM|PM)/
    end

    test "renders summary cards and date-range controls", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, _view, html} = live(conn, ~p"/dashboard/analytics")

      assert html =~ "Analytics"
      assert html =~ "Visits"
      assert html =~ "Unique visitors"
      assert html =~ "Bookings"
      assert html =~ "Conversion"
      assert html =~ "7 days"
      assert html =~ "30 days"
      assert html =~ "90 days"
    end

    test "gives each day of the chart a focusable readout", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      seed_visit(user, "linkedin", "hash-a")
      # The chart buckets visits by the organiser's day, not UTC's.
      today = profile.timezone |> DateTime.now!() |> DateTime.to_date()

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")
      doc = view |> render() |> LazyHTML.from_document()

      bars = LazyHTML.query(doc, "#visits-chart-readout [data-readout-bar]")
      assert Enum.count(bars) > 1

      assert [_only] =
               doc
               |> LazyHTML.query("#visits-chart-readout [data-readout-bar][tabindex='0']")
               |> Enum.to_list()

      assert has_element?(
               view,
               "#visits-chart-readout [role='tooltip']",
               "#{today}: 1 visit"
             )

      assert has_element?(view, "#visits-readout-#{today}[aria-label='#{today}: 1 visit']")
    end

    test "renders sources table with rows for each utm_source", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a")
      seed_visit(user, "linkedin", "hash-b")
      seed_visit(user, "twitter", "hash-c")

      {:ok, _view, html} = live(conn, ~p"/dashboard/analytics")

      assert html =~ "linkedin"
      assert html =~ "twitter"
      assert html =~ "Traffic sources"
    end

    test "the sources table counts a group session's sign-ups, the summary the session",
         %{conn: conn, user: user} do
      slot = insert(:group_meeting, organizer_user: user, capacity: 5)
      insert_list(3, :participant, meeting: slot, utm_source: "linkedin")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, "[data-testid='analytics-sources'] th:nth-child(3)", "Sign-ups")

      assert has_element?(
               view,
               "[data-testid='analytics-sources'] tbody td:nth-child(3)",
               "3"
             )
    end

    test "switching to the 7-day range makes it the active range", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      # 30 days is the default range. Every option carries aria-pressed, so the
      # chosen one is the one where it is true.
      assert has_element?(view, ~s(button[phx-value-range="30d"][aria-pressed="true"]))
      refute has_element?(view, ~s(button[phx-value-range="7d"][aria-pressed="true"]))

      view |> element(~s(button[phx-value-range="7d"])) |> render_click()

      assert has_element?(view, ~s(button[phx-value-range="7d"][aria-pressed="true"]))
      refute has_element?(view, ~s(button[phx-value-range="30d"][aria-pressed="true"]))
    end

    test "renders the device breakdown with per-device labels", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a", device_type: "mobile")
      seed_visit(user, "linkedin", "hash-b", device_type: "desktop")

      {:ok, _view, html} = live(conn, ~p"/dashboard/analytics")

      assert html =~ "Devices"
      assert html =~ "Mobile"
      assert html =~ "Desktop"
    end
  end

  describe "comparison with the previous period" do
    # The page opens on 30 days, so the previous period is 60 to 30 days ago.
    setup %{user: user} do
      user |> Changeset.change(inserted_at: days_ago(400, :second)) |> Repo.update!()
      :ok
    end

    test "says under each figure how it moved, for the chosen range", %{conn: conn, user: user} do
      seed_visit(insert(:user), nil, "elsewhere", inserted_at: days_ago(80))

      # Previous 30 days: 1 visit, 1 visitor of whom 1 booked (100.0%), 2 bookings.
      seed_visit(user, "linkedin", "old", inserted_at: days_ago(45))
      seed_booking(user, "old", days_ago(45, :second))
      seed_booking(user, nil, days_ago(40, :second))

      # Last 30 days: 3 visits, 2 visitors of whom 1 booked (50.0%), 1 booking.
      seed_visit(user, "linkedin", "new-1", inserted_at: days_ago(10))
      seed_visit(user, "linkedin", "new-1", inserted_at: days_ago(10))
      seed_visit(user, "linkedin", "new-2", inserted_at: days_ago(9))
      seed_booking(user, "new-1", days_ago(10, :second))

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, trend("visits-card"), "2 more than in the previous period")

      assert has_element?(
               view,
               trend("unique-visitors-card"),
               "1 more than in the previous period"
             )

      assert has_element?(view, trend("bookings-card"), "1 fewer than in the previous period")

      assert has_element?(
               view,
               trend("conversion-card"),
               "50.0 percentage points lower than in the previous period"
             )

      # The last 7 days and the 7 before them: nothing against the visits above.
      view |> element(~s(button[phx-value-range="7d"])) |> render_click()

      assert has_element?(view, trend("visits-card"), "3 fewer than in the previous period")
    end

    test "says so when a figure did not move", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "old", inserted_at: days_ago(61))
      seed_booking(user, nil, days_ago(45, :second))
      seed_booking(user, nil, days_ago(10, :second))

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, trend("bookings-card"), "Same as in the previous period")
    end

    test "compares only the bookings when the visits do not reach back far enough", %{
      conn: conn,
      user: user
    } do
      seed_visit(user, "linkedin", "new", inserted_at: days_ago(10))
      seed_booking(user, "new", days_ago(10, :second))

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, trend("bookings-card"), "1 more than in the previous period")
      refute has_element?(view, trend("visits-card"), "previous period")
      refute has_element?(view, trend("conversion-card"), "previous period")
    end

    test "says nothing in an organiser's first period", %{conn: conn, user: user} do
      user |> Changeset.change(inserted_at: days_ago(20, :second)) |> Repo.update!()
      seed_visit(insert(:user), nil, "elsewhere", inserted_at: days_ago(80))
      seed_visit(user, "linkedin", "new", inserted_at: days_ago(10))
      seed_booking(user, "new", days_ago(10, :second))

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, "[data-testid='visits-card']", "1")
      refute has_element?(view, "[data-testid$='-card'] p")
    end

    defp trend(card), do: "[data-testid='#{card}'] p"

    defp days_ago(days, precision \\ :microsecond),
      do: precision |> DateTime.utc_now() |> DateTime.add(-days, :day)

    defp seed_booking(user, visitor_hash, inserted_at) do
      start_time = DateTime.add(inserted_at, 90, :day)

      insert(:meeting,
        organizer_user_id: user.id,
        visitor_hash: visitor_hash,
        start_time: start_time,
        end_time: DateTime.add(start_time, 60, :minute),
        inserted_at: inserted_at
      )
    end
  end

  describe "attribution table with real booking data" do
    test "shows linkedin visit count, booking count, and conversion rate", %{
      conn: conn,
      user: user
    } do
      # 4 visits with 3 distinct visitor_hashes → 3 unique visitors
      seed_visit(user, "linkedin", "hash-uv-1")
      seed_visit(user, "linkedin", "hash-uv-2")
      seed_visit(user, "linkedin", "hash-uv-3")
      seed_visit(user, "linkedin", "hash-uv-3")

      # 2 booked meetings attributed to linkedin, distinct start times to dodge
      # unique constraint. Each carries the visitor_hash of one of the viewers
      # above, so they count as 2 distinct converting visitors — conversion is
      # measured from converting visitors, not raw booking volume.
      base = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.truncate(:second)

      insert(:meeting,
        organizer_user_id: user.id,
        utm_source: "linkedin",
        visitor_hash: "hash-uv-1",
        start_time: base,
        end_time: DateTime.add(base, 60, :minute)
      )

      insert(:meeting,
        organizer_user_id: user.id,
        utm_source: "linkedin",
        visitor_hash: "hash-uv-2",
        start_time: DateTime.add(base, 3600, :second),
        end_time: DateTime.add(base, 3600 + 60 * 60, :second)
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      # Scope the assertions to the linkedin row so bare digits can't match
      # unrelated markup (grid classes, SVG viewBox, padding, etc.).
      row_html = view |> element("tr", "linkedin") |> render()

      assert row_html =~ "linkedin"
      # Cells in order: source, visits (4), bookings (2), conversion (66.7%)
      assert row_html =~ ~r/>\s*4\s*</
      assert row_html =~ ~r/>\s*2\s*</
      # Conversion: 2 bookings / 3 unique visitors * 100 = 66.7%
      assert row_html =~ "66.7%"
    end
  end

  describe "when analytics is not allowed on the plan" do
    setup do
      feature_assigns = AppEnv.get_env(:tymeslot, :feature_assigns, [])

      with_scoped_config(
        :tymeslot,
        :feature_assigns,
        Keyword.put(feature_assigns, :analytics_allowed, false)
      )
    end

    test "shows the upgrade placeholder instead of the metrics dashboard", %{
      conn: conn,
      user: user
    } do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      # The metrics UI (range selector + refresh) must not render when locked…
      refute has_element?(view, "button[phx-click='refresh']")
      refute has_element?(view, "button[phx-value-range='7d']")
      # …and the sidebar flags Analytics as a Pro feature.
      assert has_element?(view, "[data-testid='analytics-pro-badge']")
    end
  end

  describe "when the plan check refuses despite an allowing assign" do
    defmodule DenyAnalyticsChecker do
      @behaviour Tymeslot.Features.CheckerBehaviour
      @impl Tymeslot.Features.CheckerBehaviour
      def check_access(_user_id, :analytics_allowed), do: {:error, :insufficient_plan}
      def check_access(_user_id, _feature), do: :ok
    end

    # The assign only decides what renders; the context refuses the data on
    # its own, so a wrong or stale assign cannot hand the metrics out.
    setup do
      with_scoped_config(:tymeslot, :feature_access_checker, DenyAnalyticsChecker)
    end

    test "shows the upgrade placeholder and no metrics", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      html = render(view)
      refute html =~ "linkedin"
      refute has_element?(view, "button[phx-click='refresh']")
      assert has_element?(view, "[data-testid='analytics-pro-badge']")
    end
  end

  describe "when the plan check fails rather than refuses" do
    defmodule FailingAnalyticsChecker do
      @behaviour Tymeslot.Features.CheckerBehaviour
      @impl Tymeslot.Features.CheckerBehaviour
      def check_access(_user_id, :analytics_allowed), do: {:error, :timeout}
      def check_access(_user_id, _feature), do: :ok
    end

    # A failed check says nothing about the plan, so the organiser is asked
    # to retry rather than offered an upgrade they may already have.
    setup do
      with_scoped_config(:tymeslot, :feature_access_checker, FailingAnalyticsChecker)
    end

    test "says analytics are unavailable instead of offering an upgrade", %{
      conn: conn,
      user: user
    } do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      html = render(view)
      assert html =~ "Analytics are temporarily unavailable"
      refute html =~ "linkedin"
      refute has_element?(view, "[data-testid='analytics-pro-badge']")
      assert has_element?(view, "button[phx-click='refresh']")
    end
  end

  describe "when a query fails" do
    # PostgreSQL refuses to bucket the days in a zone it does not know.
    @tag :capture_log
    test "says analytics are unavailable, and stays up", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      seed_visit(user, "linkedin", "hash-a")
      profile |> Changeset.change(timezone: "Nowhere/Land") |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert render(view) =~ "Analytics are temporarily unavailable"
      refute has_element?(view, "[data-testid='analytics-pro-badge']")

      assert view |> element("button[phx-click='refresh']") |> render_click() =~
               "Analytics are temporarily unavailable"
    end
  end

  describe "refresh" do
    test "reflects visits recorded after the initial (cached) load", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, html} = live(conn, ~p"/dashboard/analytics")
      refute html =~ "newsletter"

      # A source recorded after the first load is hidden by the 60s metrics cache…
      seed_visit(user, "newsletter", "hash-b")
      refute render(view) =~ "newsletter"

      # …until the organizer refreshes, which drops the cache entry and recomputes.
      html = view |> element("button[phx-click=\"refresh\"]") |> render_click()
      assert html =~ "newsletter"
      # The dashboard shows an "Updated <time>" stamp so the refresh is visibly felt.
      assert html =~ "Updated"
    end

    test "shows the spinner in place of the arrow until it is done", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")
      refute has_element?(view, "button[phx-click='refresh'] .spinner")

      view |> element("button[phx-click='refresh']") |> render_click()
      assert has_element?(view, "button[phx-click='refresh'] .spinner")

      send(view.pid, :stop_refresh_spin)
      refute has_element?(view, "button[phx-click='refresh'] .spinner")
    end
  end

  describe "collection start notice" do
    test "explains empty history when the window predates the launch date", %{conn: conn} do
      launch = Date.utc_today()
      with_scoped_config(:tymeslot, :booking_analytics_launch_date, launch)

      {:ok, _view, html} = live(conn, ~p"/dashboard/analytics")

      assert html =~ "Booking analytics started collecting on"
      assert html =~ Calendar.strftime(launch, "%A, %-d %B %Y")
    end

    test "shows no notice once the window starts after the launch date", %{conn: conn} do
      with_scoped_config(:tymeslot, :booking_analytics_launch_date, ~D[2000-01-01])

      {:ok, _view, html} = live(conn, ~p"/dashboard/analytics")

      refute html =~ "Booking analytics started collecting on"
    end
  end

  describe "empty / zero-data state" do
    test "renders zeroed summary and empty-state messaging with no data", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      # With no visitors there is no conversion rate: a dash, not "0.0%".
      assert has_element?(view, "[data-testid='conversion-card']", "—")
      refute has_element?(view, "[data-testid='conversion-card']", "0.0%")
      # The chart says so rather than drawing an empty 0 to 1 axis.
      assert has_element?(
               view,
               "[data-testid='visits-chart-empty']",
               "No traffic in this period yet"
             )

      refute has_element?(view, "svg[role='img']")
    end

    test "keeps the sources card titled when it has no rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(
               view,
               "[data-testid='analytics-sources']",
               "No traffic in this period yet"
             )

      assert has_element?(view, "[data-testid='analytics-sources'] > div", "Traffic sources")
    end

    test "writes the conversion rate as the organiser's language does", %{conn: conn, user: user} do
      user |> Changeset.change(locale: "de") |> Repo.update!()
      for hash <- ~w(hash-a hash-b hash-c), do: seed_visit(user, "linkedin", hash)
      insert(:meeting, organizer_user_id: user.id, utm_source: "linkedin", visitor_hash: "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, "[data-testid='conversion-card']", "33,3%")
      assert has_element?(view, "[data-testid='analytics-sources'] tbody td", "33,3%")
    end

    test "shows a conversion rate once there are visitors", %{conn: conn, user: user} do
      seed_visit(user, "linkedin", "hash-a")

      {:ok, view, _html} = live(conn, ~p"/dashboard/analytics")

      assert has_element?(view, "[data-testid='conversion-card']", "0.0%")
      refute has_element?(view, "[data-testid='visits-chart-empty']")
    end
  end

  defp seed_visit(user, utm_source, visitor_hash, opts \\ []) do
    {:ok, event} =
      EventQueries.insert(%{
        event_type: "booking_page_view",
        path: "/u/#{user.id}",
        user_id: user.id,
        visitor_hash: visitor_hash,
        utm_source: utm_source,
        device_type: Keyword.get(opts, :device_type),
        tracking_params: %{}
      })

    case Keyword.fetch(opts, :inserted_at) do
      {:ok, at} -> event |> Changeset.change(inserted_at: at) |> Repo.update!()
      :error -> event
    end
  end
end
