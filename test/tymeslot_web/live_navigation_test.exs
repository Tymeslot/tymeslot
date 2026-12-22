defmodule TymeslotWeb.LiveNavigationTest do
  @moduledoc """
  The links in chrome shared by several pages: live navigation where LiveView
  can follow it, a plain link where it cannot.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :dashboard

  import Phoenix.LiveViewTest
  import Tymeslot.Factory
  import Tymeslot.AuthTestHelpers
  import TymeslotWeb.LiveNavigationHelpers

  alias TymeslotWeb.LiveNavigation
  alias TymeslotWeb.Router

  describe "link_attrs/2" do
    test "stays live within the page's live session" do
      LiveNavigation.put_page(Router, "http://localhost/dashboard/settings?tab=x")

      assert LiveNavigation.link_attrs("/dashboard/integrations?tab=calendars") ==
               [navigate: "/dashboard/integrations?tab=calendars"]

      assert LiveNavigation.link_attrs("/dashboard/settings", :patch) ==
               [patch: "/dashboard/settings"]
    end

    test "is a plain link to another live session, a controller, or an unknown path" do
      LiveNavigation.put_page(Router, "http://localhost/dashboard")

      for path <- ["/admin", "/auth/login", "/healthcheck", "/no/such/page/here"] do
        assert LiveNavigation.link_attrs(path) == [href: path]
      end
    end

    test "is a plain link from a page the router does not serve as a LiveView" do
      LiveNavigation.put_page(Router, "http://localhost/no/such/page/here")

      assert LiveNavigation.link_attrs("/dashboard") == [href: "/dashboard"]
    end

    test "is a plain link to another site, wherever the page is" do
      assert LiveNavigation.link_attrs("https://example.com/docs") ==
               [href: "https://example.com/docs"]
    end

    test "stays live where no page was recorded" do
      assert LiveNavigation.link_attrs("/dashboard") == [navigate: "/dashboard"]
    end
  end

  describe "signed-in pages" do
    setup %{conn: conn} do
      user = insert(:user, onboarding_completed_at: DateTime.utc_now(), is_admin: true)
      insert(:profile, user: user, username: "live-nav-host")
      %{conn: conn |> init_test_session(%{}) |> log_in_user(user)}
    end

    for path <- [
          "/dashboard",
          "/dashboard/settings",
          "/dashboard/meetings",
          "/dashboard/integrations",
          "/dashboard/automation",
          "/dashboard/account"
        ] do
      test "every live link on #{path} can be followed in place", %{conn: conn} do
        {:ok, _view, html} = live(conn, unquote(path))

        assert crossing_links(html, unquote(path), Router) == []
      end
    end

    test "every live link in the admin area can be followed in place", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/admin")

      assert crossing_links(html, "/admin", Router) == []
    end

    test "the user menu leaves for the admin area with a plain link", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/account")

      html = view |> element("#user-menu button[aria-haspopup='menu']") |> render_click()

      assert crossing_links(html, "/dashboard/account", Router) == []
      assert has_element?(view, "a[href='/admin']:not([data-phx-link])")
      assert has_element?(view, "a[href='/dashboard/account'][data-phx-link]")
    end
  end
end
