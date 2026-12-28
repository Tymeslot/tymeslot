defmodule TymeslotWeb.SessionController do
  @moduledoc """
  Handles user session management including login and logout.
  """

  use TymeslotWeb, :controller
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth
  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Security.RedirectPath
  alias TymeslotWeb.AuthControllerHelpers
  alias TymeslotWeb.EmailLinkConfirmHTML
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Plugs.ReturnTo
  alias TymeslotWeb.Plugs.SignupBrowser
  alias TymeslotWeb.UserAuth

  require Logger

  @doc """
  Creates a new session for the user after authentication.
  This is called by LiveView after successful authentication to establish HTTP session.
  """
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(conn, %{"email" => email, "password" => password} = params) do
    case Auth.authenticate_user(email, password, client_opts(conn)) do
      {:ok, user, message} ->
        handle_authenticated_user(conn, user, password, message, params)

      {:error, :invalid_input, _errors} ->
        conn
        |> put_flash(:error, dgettext("auth", "Please enter your email and password."))
        |> redirect(to: ~p"/auth/login")

      {:error, _reason, message} ->
        conn
        |> put_flash(:error, message)
        |> redirect(to: ~p"/auth/login")
    end
  end

  defp handle_authenticated_user(conn, user, password, message, params) do
    case UserAuth.create_password_session(conn, user, password) do
      {:ok, updated_conn, _token} ->
        {kept, updated_conn} = ReturnTo.pop(updated_conn)

        redirect_path =
          RedirectPath.sanitize(params["redirect_to"], kept || get_success_redirect_path())

        updated_conn
        |> put_flash(:info, message)
        |> redirect(to: redirect_path)

      {:error, :invalid_password, message} ->
        conn
        |> put_flash(:error, message)
        |> redirect(to: ~p"/auth/login")

      {:error, _reason, details} ->
        Logger.error("Failed to create session", details: details)

        conn
        |> put_flash(:error, dgettext("auth", "Failed to create session. Please try again."))
        |> redirect(to: ~p"/auth/login")
    end
  end

  @doc """
  Logs out the current user by clearing their session, then sends them on to
  sign out at their identity provider when the operator has set that up
  (`Tymeslot.Auth.OAuth.ProviderLogout`).
  """
  @spec delete(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def delete(conn, params) do
    provider_logout_url = UserAuth.provider_logout_url(conn, url(conn, ~p"/auth/signed-out"))

    conn =
      conn
      |> UserAuth.delete_session()
      |> UserAuth.clear_unverified_user()

    if provider_logout_url,
      do: leave_for_provider(conn, provider_logout_url),
      else: signed_out(conn, params)
  end

  defp leave_for_provider(conn, url) do
    AuthControllerHelpers.leave_for(conn, url,
      icon: "hero-arrow-right-on-rectangle",
      title: dgettext("auth", "Sign out"),
      button: dgettext("auth", "Sign out")
    )
  end

  @doc """
  Where signing out ends. Also the address an identity provider sends the
  visitor back to, which operators register there: it carries no query string,
  since some providers accept none.
  """
  @spec signed_out(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def signed_out(conn, _params) do
    conn
    |> put_flash(:info, dgettext("auth", "Logged out successfully."))
    |> redirect(to: ~p"/auth/login?signed_out=1")
  end

  @doc """
  Landing page for the emailed verification link. Renders a confirmation
  button only: opening the link must not consume the token, or a mail scanner
  prefetching it would verify the address (and burn the link) on the user's
  behalf.
  """
  @spec confirm_verification(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def confirm_verification(conn, %{"token" => token}) do
    conn
    |> put_layout(html: false)
    |> put_view(html: EmailLinkConfirmHTML)
    |> render(:confirm,
      action: ~p"/auth/verify-complete/#{token}",
      icon: "hero-envelope",
      title: dgettext("auth", "Confirm your email address"),
      body: dgettext("auth", "Press the button below to finish verifying your email address."),
      button: dgettext("auth", "Verify email address")
    )
  end

  @doc """
  Completes email verification, signing the user in when the context allows
  it (see `Tymeslot.Auth.verify_email_and_maybe_login/2`).
  """
  @spec verify_and_login(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def verify_and_login(conn, %{"token" => token}) do
    case Auth.verify_email_and_maybe_login(token, client_opts(conn)) do
      {:ok, user, :auto_login} ->
        auto_login(conn, user)

      {:ok, user, :manual} ->
        Logger.info("Auto-login denied - not the browser that asked for the link",
          user_id: user.id
        )

        redirect_to_login_verified(conn)

      {:error, {:rate_limited, message}} ->
        conn
        |> put_flash(:error, message)
        |> redirect(to: ~p"/auth/login")

      {:error, :token_expired} ->
        conn
        |> put_flash(:error, link_expired_message())
        |> redirect(to: ~p"/auth/login")

      {:error, reason} ->
        # A spent or unknown link is what a repeated post of the confirmation
        # button gets; anything else is worth a warning.
        level = if reason == :invalid_token, do: :info, else: :warning

        Logger.log(level, "Email verification link rejected", reason: LogFormat.reason(reason))

        conn
        |> put_flash(:error, link_superseded_message())
        |> redirect(to: ~p"/auth/login")
    end
  end

  # Private functions

  defp client_opts(conn), do: [browser: SignupBrowser.id(conn)] ++ ClientIP.request_opts(conn)

  defp auto_login(conn, user) do
    Logger.info("Auto-login approved - same browser", user_id: user.id)

    case UserAuth.create_session(conn, user, provider: account_provider(user)) do
      {:ok, updated_conn, _token} ->
        # Signed in on a later request than the one that brought the page the
        # visitor asked for, so it comes from the session.
        {kept, updated_conn} = ReturnTo.pop(updated_conn)

        updated_conn
        |> UserAuth.clear_unverified_user()
        |> put_flash(
          :success,
          dgettext("auth", "Your email has been successfully verified! You're now logged in.")
        )
        |> redirect(to: kept || get_success_redirect_path())

      {:error, _reason, details} ->
        Logger.error("Failed to create session after verification", details: details)
        redirect_to_login_verified(conn)
    end
  end

  # The provider an account signs in with, `nil` for a password account. An
  # account made with a provider has no password, so whoever asked for its link
  # had just been to the provider.
  defp account_provider(user) do
    case Providers.parse(user.provider) do
      {:ok, provider} -> provider
      {:error, :unsupported_provider} -> nil
    end
  end

  defp redirect_to_login_verified(conn) do
    conn
    |> put_flash(
      :info,
      dgettext("auth", "Your email has been successfully verified! Please log in to continue.")
    )
    |> redirect(to: ~p"/auth/login")
  end

  # Shown when a verification link's token is no longer in the database: most
  # commonly because a newer verification email was requested (each request
  # rotates the token), but also for already-used or malformed links.
  defp link_superseded_message do
    dgettext(
      "auth",
      "This verification link is no longer valid. If you've requested a newer verification email, please open the link in the most recent one."
    )
  end

  # Shown when the token is still on record but its 24-hour validity window lapsed.
  defp link_expired_message do
    dgettext(
      "auth",
      "This verification link has expired. Please request a new verification email to continue."
    )
  end

  defp get_success_redirect_path do
    Config.success_redirect_path()
  end
end
