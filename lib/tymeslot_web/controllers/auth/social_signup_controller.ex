defmodule TymeslotWeb.SocialSignupController do
  @moduledoc """
  The emailed link that finishes a social sign-up with a typed address.

  In the browser the sign-up was started in, the page has a button that
  creates the account. Anywhere else it asks the reader to sign in with the
  provider first, and the account is created by that sign-in's callback
  (`TymeslotWeb.OAuthController`), only if it is the identity the sign-up was
  started with; see `Tymeslot.Auth.OAuth.SignupConfirmation`.
  """

  use TymeslotWeb, :controller
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth
  alias Tymeslot.Auth.OAuth.Providers
  alias TymeslotWeb.AuthControllerHelpers
  alias TymeslotWeb.EmailLinkConfirmHTML
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.OAuthController.SignupResponse
  alias TymeslotWeb.OAuthFlow
  alias TymeslotWeb.Plugs.SignupBrowser

  @doc """
  The page the link opens. It creates nothing by itself, or a mail scanner
  prefetching the link would create the account.
  """
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"token" => token}) do
    case next_step(conn, token) do
      {:ok, _provider, :confirm} -> render_page(conn, :confirm, confirm_assigns(token))
      {:ok, provider, :sign_in} -> render_page(conn, :continue, sign_in_assigns(token, provider))
      {:error, :invalid_link} -> SignupResponse.refuse_link(conn)
    end
  end

  @doc """
  Creates the account, verified, and signs its owner in. A browser that has
  to sign in with the provider first is sent back to the page, which says so.
  """
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(conn, %{"token" => token}) do
    with_rate_limit(conn, :completion, fn ->
      case OAuthFlow.finish_signup(conn, token) do
        {:error, :not_holder, conn} -> redirect(conn, to: ~p"/auth/oauth/confirm/#{token}")
        {:error, :invalid_link, conn} -> SignupResponse.refuse_link(conn)
        result -> SignupResponse.respond(result)
      end
    end)
  end

  @doc """
  Starts the provider sign-in that finishes the sign-up in this browser.

  A link rather than a form: it changes nothing by itself, and the CSP
  `form-action` directive would block a form's redirect to a provider host it
  does not list.
  """
  @spec sign_in(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def sign_in(conn, %{"token" => token}) do
    with_rate_limit(conn, :initiation, fn ->
      case next_step(conn, token) do
        {:ok, provider, _step} ->
          {conn, authorize_url} = OAuthFlow.authorize_link(conn, provider, {:signup, token})
          redirect(conn, external: authorize_url)

        {:error, :invalid_link} ->
          SignupResponse.refuse_link(conn)
      end
    end)
  end

  defp next_step(conn, token),
    do: Auth.social_signup_next_step(token, browser: SignupBrowser.id(conn))

  defp with_rate_limit(conn, action, on_allowed) do
    case Auth.check_social_rate_limit(action, ClientIP.request_opts(conn)) do
      :ok ->
        on_allowed.()

      {:error, :rate_limited, _message} ->
        AuthControllerHelpers.handle_rate_limited(
          conn,
          dgettext("auth_oauth", "Too many registration attempts. Please try again later."),
          ~p"/auth/login"
        )
    end
  end

  defp render_page(conn, template, assigns) do
    conn
    |> put_layout(html: false)
    |> put_view(html: EmailLinkConfirmHTML)
    |> render(template, assigns)
  end

  defp confirm_assigns(token) do
    [
      action: ~p"/auth/oauth/confirm/#{token}",
      icon: "hero-envelope",
      title: dgettext("auth_oauth", "Finish signing up"),
      body:
        dgettext(
          "auth_oauth",
          "Press the button below to confirm your email address and create your account."
        ),
      button: dgettext("auth_oauth", "Create my account")
    ]
  end

  defp sign_in_assigns(token, provider) do
    name = Providers.name(provider)

    [
      href: ~p"/auth/oauth/confirm/#{token}/sign-in",
      icon: "hero-envelope",
      title: dgettext("auth_oauth", "Finish signing up"),
      body:
        dgettext(
          "auth_oauth",
          "You started signing up in a different browser. Sign in with the same %{provider} account to finish. If you didn't sign up, close this page and no account will be created.",
          provider: name
        ),
      button: dgettext("auth_oauth", "Sign in with %{provider}", provider: name)
    ]
  end
end
