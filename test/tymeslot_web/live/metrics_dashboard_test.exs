defmodule TymeslotWeb.MetricsDashboardTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :infrastructure

  import Phoenix.LiveViewTest
  import Tymeslot.AdminPageHelpers
  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Auth.AdminRoles

  describe "as an admin" do
    setup :admin_conn

    test "shows the application metrics", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/admin/metrics/metrics?nav=bookings")

      assert html =~ "tymeslot.booking.created.count"
    end

    # The endpoint carries no request logger plug for the page to read.
    test "offers no Request Logger page", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/admin/metrics/home")

      refute html =~ "Request Logger"
    end

    test "files the platform metrics under one tab of their own", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/admin/metrics/metrics?nav=platform")

      assert html =~ "tymeslot.crash_reporter.dropped.count"
      assert html =~ "tymeslot.cache.lookup.count"
      assert html =~ "vm.memory.total"
      assert html =~ "phoenix.endpoint.stop.duration"
    end

    test "has no request logger page", %{conn: conn} do
      assert_raise Phoenix.LiveDashboard.PageNotFound, fn ->
        get(conn, "/admin/metrics/request_logger")
      end
    end

    test "is not found when the admin UI is switched off", %{conn: conn} do
      with_scoped_config(:tymeslot, enable_admin_ui: false)

      assert conn |> get("/admin/metrics") |> response(404)
    end
  end

  # Demotion leaves the admin's socket open: only the dashboard's own hooks
  # (`EnsureAdminHook`) stop it showing them more.
  describe "once the admin is demoted" do
    setup :admin_conn

    test "a patch to another page sends them to their dashboard", %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, "/admin/metrics/home")
      {:ok, _demoted} = AdminRoles.demote(insert(:user, is_admin: true), admin.id)

      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               render_patch(view, "/admin/metrics/metrics?nav=platform")
    end

    test "a message the page receives once the recheck is due sends them to their dashboard",
         %{conn: conn, admin: admin} do
      with_scoped_config(:tymeslot, admin_recheck_interval_ms: 0)
      {:ok, view, _html} = live(conn, "/admin/metrics/home")
      {:ok, _demoted} = AdminRoles.demote(insert(:user, is_admin: true), admin.id)

      send(view.pid, :refresh)

      assert %{"error" => "Your admin access has been revoked."} =
               assert_redirect(view, "/dashboard")
    end

    # The metrics page receives a message per telemetry event it charts, so
    # messages recheck at most once per interval (five seconds by default).
    test "a message before the recheck is due leaves the page open", %{
      conn: conn,
      admin: admin
    } do
      {:ok, view, _html} = live(conn, "/admin/metrics/home")
      {:ok, _demoted} = AdminRoles.demote(insert(:user, is_admin: true), admin.id)

      send(view.pid, :refresh)

      assert render(view) =~ "Phoenix LiveDashboard"
    end
  end

  describe "as anyone else" do
    setup do
      with_scoped_config(:tymeslot, router: TymeslotWeb.Router, enable_admin_ui: true)
    end

    test "sends a signed-in user who is not an admin to their dashboard", %{conn: conn} do
      conn = log_in_user(conn, insert(:user, is_admin: false))

      assert conn |> get("/admin/metrics") |> redirected_to() == ~p"/dashboard"
    end

    test "sends a visitor to the login page", %{conn: conn} do
      assert conn |> get("/admin/metrics") |> redirected_to() =~ "/auth/login"
    end
  end
end
