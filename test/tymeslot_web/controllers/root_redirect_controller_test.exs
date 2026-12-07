defmodule TymeslotWeb.RootRedirectControllerTest do
  use TymeslotWeb.ConnCase, async: true
  @moduletag :utils

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AuthTestHelpers
  alias Tymeslot.Factory

  setup do
    # Standalone: the endpoint routes to Core's own router.
    with_scoped_config(:tymeslot, :router, TymeslotWeb.Router)
  end

  describe "GET /" do
    test "redirects to dashboard if user is logged in", %{conn: conn} do
      user = Factory.insert(:user)
      conn = conn |> AuthTestHelpers.log_in_user(user) |> get(~p"/")

      assert redirected_to(conn) == "/dashboard"
    end

    test "redirects to login if unauthenticated and standalone (docker)", %{conn: conn} do
      with_scoped_system_env(%{"DEPLOYMENT_TYPE" => "docker"})
      conn = get(conn, ~p"/")

      assert redirected_to(conn) == "/auth/login"
    end

    test "redirects to login if unauthenticated and standalone (cloudron)", %{conn: conn} do
      with_scoped_system_env(%{"DEPLOYMENT_TYPE" => "cloudron"})
      conn = get(conn, ~p"/")

      assert redirected_to(conn) == "/auth/login"
    end
  end
end
