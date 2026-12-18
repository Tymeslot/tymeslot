defmodule TymeslotWeb.AdminLiveTabsTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :infrastructure

  import Phoenix.LiveViewTest
  import Tymeslot.AdminPageHelpers

  setup :admin_conn

  describe "how the admin panel splits settings across tabs" do
    test "each tab renders only its own sections", %{conn: conn} do
      {:ok, _lv, auth} = live(conn, ~p"/admin/authentication")
      {:ok, _lv, email} = live(conn, ~p"/admin/email")
      {:ok, _lv, general} = live(conn, ~p"/admin/general")

      # Named headings still group the sections within a tab.
      assert auth =~ "Authentication"
      assert auth =~ ~r/<h3[^>]*>\s*Bot protection\s*</
      assert email =~ "Admin alerts"
      assert email =~ "Email branding"
      assert general =~ "Payments"
      assert general =~ "Analytics"
      assert general =~ "Localisation"

      # And a tab must not leak another tab's settings onto the page.
      refute auth =~ "Email brand name"
      refute email =~ "Password authentication"
      refute general =~ "Password authentication"
    end

    test "the tab bar links every tab and marks the active one", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/admin/email")

      for path <- ~w(/admin/authentication /admin/email /admin/general /admin/users) do
        assert html =~ ~s(href="#{path}")
      end

      # The active pill is the one carrying the selected styling.
      assert html =~ ~r/href="\/admin\/email"[^>]*class="[^"]*bg-turquoise-700/
    end

    test "Back to Dashboard navigates rather than patches, as it leaves this LiveView", %{
      conn: conn
    } do
      {:ok, lv, _html} = live(conn, ~p"/admin/general")

      assert has_element?(
               lv,
               ~s(a[href="/dashboard"][data-phx-link="redirect"]),
               "Back to Dashboard"
             )
    end
  end

  describe "the links to the operational dashboards" do
    test "lead from every tab to pages that open", %{conn: conn} do
      for path <- [
            ~p"/admin/authentication",
            ~p"/admin/email",
            ~p"/admin/general",
            ~p"/admin/users"
          ] do
        {:ok, lv, _html} = live(conn, path)

        assert has_element?(lv, ~s(#admin-dashboards a[href="/admin/metrics"]), "Metrics")
        assert has_element?(lv, ~s(#admin-dashboards a[href="/admin/errors"]), "Errors")
      end

      assert {:ok, _metrics, _html} = conn |> live("/admin/metrics") |> follow_redirect(conn)
      assert {:ok, _errors, _html} = live(conn, "/admin/errors")
    end
  end

  describe "the installed version" do
    test "is shown on every tab", %{conn: conn} do
      version = to_string(Application.spec(:tymeslot, :vsn))

      for path <- [
            ~p"/admin/authentication",
            ~p"/admin/email",
            ~p"/admin/general",
            ~p"/admin/users"
          ] do
        {:ok, lv, _html} = live(conn, path)

        assert lv |> element("#admin-version") |> render() =~ "Version #{version}"
      end
    end
  end
end
