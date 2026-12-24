defmodule TymeslotWeb.OAuthController.SignupResponse do
  @moduledoc """
  How a finished social sign-up is answered, whichever way it finished: from
  the complete-registration form, from the emailed link, or from the provider
  sign-in that link asked for. A welcome on success, and otherwise a flash on
  the login page.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  use Phoenix.VerifiedRoutes,
    endpoint: TymeslotWeb.Endpoint,
    router: TymeslotWeb.Router,
    statics: TymeslotWeb.static_paths()

  import Phoenix.Controller, only: [put_flash: 3, redirect: 2]

  alias Tymeslot.Auth.OAuth.Providers
  alias TymeslotWeb.OAuthFlow
  alias TymeslotWeb.Plugs.ReturnTo

  @doc "Answers the outcome of a social sign-up."
  @spec respond(OAuthFlow.signup_result()) :: Plug.Conn.t()
  def respond({:ok, authed_conn, provider}) do
    {kept, authed_conn} = ReturnTo.pop(authed_conn)

    authed_conn
    |> put_flash(
      :info,
      dgettext("auth_oauth", "Welcome! You've successfully signed up with %{provider}.",
        provider: Providers.name(provider)
      )
    )
    |> redirect(to: kept || ~p"/dashboard")
  end

  def respond({:error, :invalid_state, conn}),
    do: to_login(conn, dgettext("auth_oauth", "Security validation failed. Please try again."))

  def respond({:error, reason, provider, conn}),
    do: to_login(conn, failure_message(reason, provider))

  @doc "Answers a sign-up link that can no longer be used."
  @spec refuse_link(Plug.Conn.t()) :: Plug.Conn.t()
  def refuse_link(conn), do: to_login(conn, invalid_link_message())

  defp to_login(conn, message) do
    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/auth/login")
  end

  defp failure_message(:invalid_link, _provider), do: invalid_link_message()

  defp failure_message(:not_holder, provider),
    do:
      dgettext(
        "auth_oauth",
        "This sign-up was started with a different %{provider} account. To use yours, sign up with it here.",
        provider: Providers.name(provider)
      )

  defp failure_message(:session_failed, _provider),
    do: dgettext("auth_oauth", "Failed to create session. Please try again.")

  defp failure_message(:oauth_error, provider),
    do:
      dgettext("auth_oauth", "Failed to authenticate with %{provider}.",
        provider: Providers.name(provider)
      )

  defp failure_message(:general_error, provider),
    do:
      dgettext("auth_oauth", "An error occurred during %{provider} authentication.",
        provider: Providers.name(provider)
      )

  defp invalid_link_message,
    do: dgettext("auth_oauth", "This link is no longer valid. Please sign in to continue.")
end
