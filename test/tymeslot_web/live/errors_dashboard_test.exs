defmodule TymeslotWeb.ErrorsDashboardTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :infrastructure

  import Phoenix.LiveViewTest
  import Tymeslot.AdminPageHelpers
  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias ErrorTracker.Error
  alias Tymeslot.Auth.AdminRoles
  alias Tymeslot.Repo

  describe "as an admin" do
    setup [:admin_conn, :recorded_error]

    test "lists the recorded errors and opens one", %{conn: conn, error: error} do
      {:ok, view, _html} = live(conn, "/admin/errors")

      assert {:ok, _show, html} =
               view
               |> element(~s(a[href^="/admin/errors/#{error.id}"]))
               |> render_click()
               |> follow_redirect(conn)

      assert html =~ "calendar went missing"
    end

    test "resolves an error", %{conn: conn, error: error} do
      {:ok, view, _html} = live(conn, "/admin/errors/#{error.id}")

      view |> element(~s(button[phx-click="resolve"])) |> render_click()

      assert Repo.reload!(error).status == :resolved
    end

    test "mutes an error", %{conn: conn, error: error} do
      {:ok, view, _html} = live(conn, "/admin/errors/#{error.id}")

      view |> element(~s([phx-click="mute"])) |> render_click()

      assert Repo.reload!(error).muted
    end

    # The page's script and styles are inline, so the content security policy
    # blocks the script unless it carries the request's nonce.
    test "gives its inline script the nonce of the content security policy", %{conn: conn} do
      conn = get(conn, "/admin/errors")

      assert [policy] = get_resp_header(conn, "content-security-policy")
      assert [_match, nonce] = Regex.run(~r/script-src [^;]*'nonce-([^']+)'/, policy)
      assert html_response(conn, 200) =~ ~s(<script nonce="#{nonce}">)
    end

    test "is not found when the admin UI is switched off", %{conn: conn} do
      with_scoped_config(:tymeslot, enable_admin_ui: false)

      assert conn |> get("/admin/errors") |> response(404)
    end
  end

  # Demotion leaves the admin's socket open: only the dashboard's own hooks
  # (`EnsureAdminHook`) stop it acting on what they send.
  describe "once the admin is demoted" do
    setup [:admin_conn, :recorded_error]

    test "an action is refused and sends them to their dashboard",
         %{conn: conn, admin: admin, error: error} do
      {:ok, view, _html} = live(conn, "/admin/errors/#{error.id}")
      {:ok, _demoted} = AdminRoles.demote(insert(:user, is_admin: true), admin.id)

      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               view |> element(~s([phx-click="mute"])) |> render_click()

      assert %Error{muted: false} = Repo.reload!(error)
    end
  end

  describe "as anyone else" do
    setup do
      with_scoped_config(:tymeslot, router: TymeslotWeb.Router, enable_admin_ui: true)
    end

    setup :recorded_error

    test "sends a signed-in user who is not an admin to their dashboard",
         %{conn: conn, error: error} do
      conn = log_in_user(conn, insert(:user, is_admin: false))

      assert conn |> get("/admin/errors") |> redirected_to() == ~p"/dashboard"
      assert conn |> get("/admin/errors/#{error.id}") |> redirected_to() == ~p"/dashboard"
    end

    test "sends a visitor to the login page", %{conn: conn} do
      assert conn |> get("/admin/errors") |> redirected_to() =~ "/auth/login"
    end
  end

  defp recorded_error(_context) do
    error = insert(:tracked_error, reason: "calendar went missing")
    insert(:tracked_error_occurrence, error: error, reason: "calendar went missing")

    {:ok, error: error}
  end
end
