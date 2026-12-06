defmodule TymeslotWeb.NotFoundTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :plugs
  @moduletag :auth

  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  setup do
    # Under a downstream overlay the endpoint routes through that overlay's
    # router; point it at Core's so the admin scope's own plugs are reached.
    with_scoped_config(:tymeslot, router: TymeslotWeb.Router, enable_admin_ui: false)
  end

  describe "a plug answering 404" do
    test "serves the same bare branded page as the catch-all route", %{conn: conn} do
      # Rendered inside the root layout, the page would carry a canonical link
      # advertising the missing URL, and would tell a probe this 404 differs
      # from a genuinely unmatched path.
      conn = log_in_user(conn, insert(:user, is_admin: true))

      body = conn |> get(~p"/admin") |> response(404)

      assert body =~ "This page doesn&#39;t exist"
      refute body =~ ~s(rel="canonical")
    end
  end
end
