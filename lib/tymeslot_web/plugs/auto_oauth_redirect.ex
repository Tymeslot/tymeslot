defmodule TymeslotWeb.Plugs.AutoOAuthRedirect do
  @moduledoc """
  Starts generic OAuth from the login page when it is the only way in.

  Runs after `ReturnTo`, so a guarded page is already in the session before
  the OAuth round trip. Signed-out, error, and flash-bearing landings stay on
  the login page rather than starting another flow.

  So does every visit from a browser that signed out, until it signs in again.
  Signing out disconnects the other open tabs, which reload by themselves a few
  seconds later and arrive here from the page they were on; a provider that
  still has a session would sign the visitor straight back in.

  The flash is cleared on the way out. The one a guarded page leaves ("You
  must be logged in") is addressed to the login page this plug skips, and a
  flash survives every redirect, so it would otherwise ride through the
  provider's round trip and greet the user on the page they signed in to.
  """

  @behaviour Plug

  use Phoenix.VerifiedRoutes,
    endpoint: TymeslotWeb.Endpoint,
    router: TymeslotWeb.Router,
    statics: TymeslotWeb.static_paths()

  import Plug.Conn, only: [halt: 1]

  alias Phoenix.Controller
  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Infrastructure.Config
  alias TymeslotWeb.UserAuth

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{method: "GET", request_path: "/auth/login"} = conn, _opts) do
    if is_nil(conn.assigns[:current_user]) and sso_only?() and
         not UserAuth.signed_out?(conn) and ordinary_entry?(conn) do
      conn
      |> Controller.clear_flash()
      |> Controller.redirect(to: ~p"/auth/oauth")
      |> halt()
    else
      conn
    end
  end

  def call(conn, _opts), do: conn

  defp sso_only? do
    not Config.password_auth_enabled?() and match?([%{slug: "oauth"}], Providers.enabled())
  end

  defp ordinary_entry?(conn) do
    params = conn.query_params

    not Map.has_key?(params, "signed_out") and not Map.has_key?(params, "error") and
      (Map.has_key?(params, "redirect_to") or Enum.empty?(conn.assigns[:flash] || %{}))
  end
end
