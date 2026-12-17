defmodule TymeslotWeb.MetricsDashboardTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :infrastructure

  import Phoenix.LiveViewTest
  import Tymeslot.AdminPageHelpers
  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  describe "as an admin" do
    setup :admin_conn

    test "shows the application metrics", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/admin/metrics/metrics?nav=bookings")

      assert html =~ "tymeslot.booking.created.count"
    end

    test "is not found when the admin UI is switched off", %{conn: conn} do
      with_scoped_config(:tymeslot, enable_admin_ui: false)

      assert conn |> get("/admin/metrics") |> response(404)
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
