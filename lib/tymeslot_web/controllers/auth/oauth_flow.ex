defmodule TymeslotWeb.OAuthFlow do
  @moduledoc """
  The web adapter for social sign-in: starting the flow at the provider,
  handling its callback, and signing an account in on the connection.
  Returns tagged result tuples.

  It lives in the web layer because the flow is carried by the connection:
  the OAuth state and PKCE verifier sit in the Plug session between the
  redirect and the callback (`TymeslotWeb.OAuthFlow.State`), and a sign-in
  ends in a session cookie (`TymeslotWeb.UserAuth`). Every decision (the
  code exchange, which account an identity belongs to, whether it may sign in
  or must verify first, whether a new one may be created) is the domain's,
  reached through `Tymeslot.Auth`.

  All presentation concerns (flash messages, HTTP redirects) are the
  responsibility of the calling controller.
  """

  import Plug.Conn, only: [put_session: 3, get_session: 2, delete_session: 2]

  require Logger

  alias Phoenix.Token
  alias Tymeslot.Auth
  alias Tymeslot.Auth.Invitations
  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Auth.Telemetry
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.OAuthFlow.State
  alias TymeslotWeb.Plugs.LocalePlug
  alias TymeslotWeb.Plugs.SignupBrowser
  alias TymeslotWeb.UserAuth

  @type provider :: Providers.provider()

  @type oauth_callback_params :: %{code: String.t(), state: String.t(), provider: provider()}

  # The emailed link a social sign-in was started from rides in the session,
  # encrypted, across the provider's round trip, and expires with the flow's
  # state (`TymeslotWeb.OAuthFlow.State`).
  @link_session_key "_oauth_link"
  @link_salt "oauth emailed link"
  @link_max_age 600

  @typedoc """
  An emailed link whose token a provider sign-in completes: an invitation to
  accept, or a social sign-up to finish.
  """
  @type link :: {:invitation | :signup, String.t()}

  @type invitation_result ::
          {:ok, Plug.Conn.t(), provider()}
          | {:error, :invalid_state, Plug.Conn.t()}
          | {:error, Invitations.provider_accept_error() | :session_failed, provider(),
             Plug.Conn.t()}

  @type signup_result ::
          {:ok, Plug.Conn.t(), provider()}
          | {:error, :invalid_state, Plug.Conn.t()}
          | {:error,
             :invalid_link | :not_holder | :oauth_error | :general_error | :session_failed,
             provider(), Plug.Conn.t()}

  @type flow_result ::
          {:ok, Plug.Conn.t(), provider()}
          | {:verification_required, Plug.Conn.t(), provider(), :sent | :rate_limited | :failed}
          | {:registration_required, Plug.Conn.t(), provider(), map()}
          | {:error, :invalid_state, Plug.Conn.t()}
          | {:error, :oauth_error | :general_error | :session_failed, provider(), Plug.Conn.t()}
          | {:error, :registration_disabled | :email_already_taken | :invitation_pending,
             provider(), Plug.Conn.t()}

  @doc """
  Starts a sign-in: issues the state and PKCE verifier into the session and
  returns the provider's authorise URL.
  """
  @spec authorize(Plug.Conn.t(), provider()) :: {Plug.Conn.t(), String.t()}
  def authorize(conn, provider) do
    {conn, flow} = State.generate_and_store_state(conn)
    {conn, Auth.social_authorize_url(provider, callback_url(conn, provider), flow)}
  end

  @doc """
  Starts a social sign-in that completes `link` rather than signing in or
  registering: stores it for the callback, then starts the flow as
  `authorize/2` does.
  """
  @spec authorize_link(Plug.Conn.t(), provider(), link()) :: {Plug.Conn.t(), String.t()}
  def authorize_link(conn, provider, link) do
    conn
    |> put_session(@link_session_key, Token.encrypt(conn, @link_salt, link))
    |> authorize(provider)
  end

  @doc """
  Forgets any emailed link an earlier flow left in the session, so an ordinary
  sign-in started afterwards does not complete it.
  """
  @spec forget_link(Plug.Conn.t()) :: Plug.Conn.t()
  def forget_link(conn), do: delete_session(conn, @link_session_key)

  @doc """
  The emailed link the flow in progress completes, if any, removed from the
  session. One past the flow's lifetime counts as none.
  """
  @spec pop_link(Plug.Conn.t()) :: {link() | nil, Plug.Conn.t()}
  def pop_link(conn) do
    link =
      with stored when is_binary(stored) <- get_session(conn, @link_session_key),
           {:ok, link} <- Token.decrypt(conn, @link_salt, stored, max_age: @link_max_age) do
        link
      else
        _missing_or_expired -> nil
      end

    {link, forget_link(conn)}
  end

  @doc """
  Finishes the social sign-up its emailed link's `token` describes, in the
  browser it was started in, and signs the new account in. In any other
  browser, `{:error, :not_holder, conn}`: the reader signs in with the
  provider first (`authorize_link/3`).
  """
  @spec finish_signup(Plug.Conn.t(), String.t()) ::
          {:ok, Plug.Conn.t(), provider()}
          | {:error, :invalid_link | :not_holder, Plug.Conn.t()}
          | {:error, :session_failed, provider(), Plug.Conn.t()}
  def finish_signup(conn, token) do
    case Auth.confirm_social_signup(token, client_opts(conn)) do
      {:ok, provider, user} -> create_user_session(conn, user, provider)
      {:error, reason} -> {:error, reason, conn}
    end
  end

  @doc """
  Handles the callback of a flow started from a sign-up link by
  `authorize_link/3`: checks the flow's state, lets the domain finish the
  sign-up if it was started with this identity, and signs the account in.
  """
  @spec handle_signup_callback(Plug.Conn.t(), oauth_callback_params(), String.t()) ::
          signup_result()
  def handle_signup_callback(conn, %{provider: provider} = params, token) do
    result = confirm_signup(conn, params, token)
    report_callback(result, provider)
    result
  end

  defp confirm_signup(conn, %{code: code, state: state, provider: provider}, token) do
    with {:ok, conn, code_verifier} <- validate_oauth_state(conn, state, provider) do
      case Auth.confirm_social_signup_with_provider(
             token,
             provider,
             code,
             code_verifier,
             callback_url(conn, provider),
             ClientIP.request_opts(conn)
           ) do
        {:ok, _provider, user, id_token} -> create_user_session(conn, user, provider, id_token)
        {:error, reason} -> {:error, reason, provider, conn}
      end
    end
  end

  @doc """
  Handles the callback of a flow started from an invitation by
  `authorize_link/3`: checks the flow's state, lets the domain link the
  identity to the invited account
  (`Tymeslot.Auth.Invitations.accept_with_provider/6`), and signs it in.
  """
  @spec handle_invitation_callback(Plug.Conn.t(), oauth_callback_params(), String.t()) ::
          invitation_result()
  def handle_invitation_callback(conn, %{provider: provider} = params, token) do
    result = accept_invitation(conn, params, token)
    report_callback(result, provider)
    result
  end

  defp accept_invitation(conn, %{code: code, state: state, provider: provider}, token) do
    with {:ok, conn, code_verifier} <- validate_oauth_state(conn, state, provider) do
      opts = [detected_locale: LocalePlug.detected_locale(conn)] ++ ClientIP.request_opts(conn)

      case Invitations.accept_with_provider(
             token,
             provider,
             code,
             code_verifier,
             callback_url(conn, provider),
             opts
           ) do
        {:ok, user, id_token} -> create_user_session(conn, user, provider, id_token)
        {:error, reason} -> {:error, reason, provider, conn}
      end
    end
  end

  @doc """
  Handles the complete OAuth callback flow: checks the flow's state and
  recovers its PKCE verifier, lets the domain decide what the callback means
  (`Tymeslot.Auth.resolve_social_callback/5`), and carries the outcome onto
  the connection.

  Returns a tagged tuple describing the outcome. Callers are responsible for
  translating each variant into flash messages and HTTP redirects:

  - `{:ok, conn, provider}` - session established; redirect to success path.
  - `{:verification_required, conn, provider, delivery}` - the account's
    email is unverified; no session, see `sign_in/3`.
  - `{:registration_required, conn, provider, params}` - new user; redirect to
    the registration form, passing `params` as query string.
  - `{:error, :invalid_state, conn}` - CSRF state mismatch.
  - `{:error, :oauth_error, provider, conn}` - the provider refused the code
    exchange or a request made with its token.
  - `{:error, :general_error, provider, conn}` - the provider could not be
    reached, or its response was unusable.
  - `{:error, :session_failed, provider, conn}` - OAuth succeeded but session
    creation failed.
  - `{:error, :email_already_taken, provider, conn}` - no account carries this
    provider ID, but the email belongs to an account created another way.
  - `{:error, :invitation_pending, provider, conn}` - no account carries this
    provider ID, and the email belongs to an invited account not yet accepted.
  - `{:error, :registration_disabled, provider, conn}` - a new identity, and
    sign-ups are closed.
  """
  @spec handle_oauth_callback(Plug.Conn.t(), oauth_callback_params()) :: flow_result()
  def handle_oauth_callback(conn, %{provider: provider} = params) do
    result = resolve_callback(conn, params)
    report_callback(result, provider)
    result
  end

  defp resolve_callback(conn, %{code: code, state: state, provider: provider}) do
    with {:ok, conn, code_verifier} <- validate_oauth_state(conn, state, provider) do
      provider
      |> Auth.resolve_social_callback(
        code,
        code_verifier,
        callback_url(conn, provider),
        client_opts(conn)
      )
      |> carry(conn, provider)
    end
  end

  @doc """
  Signs in the account a social sign-in resolved to, provided its email is
  verified; the domain decides (`Tymeslot.Auth.admit_social_user/3`).

  An unverified account gets no session: it has been resent its
  verification link, and the conn remembers it for the verify-email screen.
  The last element of `:verification_required` says whether the email went
  out (`:sent`), was refused by the rate limiter (`:rate_limited`) or failed
  (`:failed`).
  """
  @spec sign_in(Plug.Conn.t(), map(), provider()) :: flow_result()
  def sign_in(conn, user, provider) do
    user
    |> Auth.admit_social_user(provider, client_opts(conn))
    |> carry(conn, provider)
  end

  # One count per callback that reaches the flow: a sign-in, an invitation or a
  # sign-up link; one refused before it is counted by `OAuthController`. A
  # callback that sends the visitor on to register succeeded as far as the
  # provider is concerned; one that finds an unverified account is refused a
  # session.
  defp report_callback(result, provider) do
    {outcome, reason} = callback_outcome(result)
    Telemetry.oauth_completed(provider, outcome, reason)
  end

  defp callback_outcome({:ok, _conn, _provider}), do: {:success, :none}

  defp callback_outcome({:registration_required, _conn, _provider, _pending}),
    do: {:success, :none}

  defp callback_outcome({:verification_required, _conn, _provider, _delivery}),
    do: {:failure, :email_not_verified}

  defp callback_outcome({:error, :invalid_state, _conn}), do: {:failure, :invalid_state}
  defp callback_outcome({:error, reason, _provider, _conn}), do: {:failure, reason}

  defp carry({:sign_in, user}, conn, provider), do: create_user_session(conn, user, provider)

  defp carry({:sign_in, user, id_token}, conn, provider),
    do: create_user_session(conn, user, provider, id_token)

  defp carry({:verify, user, delivery}, conn, provider),
    do:
      {:verification_required, UserAuth.put_unverified_user(conn, user, delivery), provider,
       delivery}

  defp carry({:register, pending}, conn, provider),
    do: {:registration_required, conn, provider, pending}

  defp carry({:error, reason}, conn, provider), do: {:error, reason, provider, conn}

  # The provider is threaded in purely so the audit entry can name it: a
  # social auth failure that cannot distinguish Google from GitHub is not much
  # of an audit trail.
  defp validate_oauth_state(conn, state, provider) do
    case State.validate_state(conn, state) do
      {:ok, code_verifier} ->
        {:ok, State.clear_oauth_state(conn), code_verifier}

      {:error, :invalid_state} ->
        Logger.warning("OAuth callback received with invalid or missing state parameter")

        log_social_auth(provider, false, conn, %{
          oauth_state_valid: false,
          error_reason: "invalid_state"
        })

        {:error, :invalid_state, conn}
    end
  end

  defp client_opts(conn), do: [browser: SignupBrowser.id(conn)] ++ ClientIP.request_opts(conn)

  # The client this conn came from, on a social-auth audit entry.
  defp log_social_auth(provider, success, conn, details),
    do: Auth.log_social_auth(provider, success, details, ClientIP.request_opts(conn))

  # The endpoint's configured URL when the conn went through one (every real
  # request does), else one built from the conn itself.
  defp callback_url(conn, provider), do: base_url(conn) <> Providers.callback_path(provider)

  defp base_url(%{private: %{phoenix_endpoint: endpoint}}) when endpoint != nil,
    do: endpoint.url()

  defp base_url(conn) do
    case {conn.scheme, conn.port} do
      {:https, 443} -> "https://#{conn.host}"
      {:http, 80} -> "http://#{conn.host}"
      {scheme, port} -> "#{scheme}://#{conn.host}:#{port}"
    end
  end

  # A sign-up finished after its callback (the form, or the emailed link) has no
  # ID token left to keep: it is too large to carry in the session cookie.
  defp create_user_session(conn, user, provider, id_token \\ nil) do
    case UserAuth.create_session(conn, %{id: user.id}, provider: provider, id_token: id_token) do
      {:ok, session_conn, _token} ->
        Telemetry.login_completed(:oauth, provider)

        # Map.get/2 rather than user.email: an audit line must never be the
        # thing that fails an otherwise successful login.
        log_social_auth(provider, true, session_conn, %{
          user_id: Map.get(user, :id),
          email: Map.get(user, :email),
          oauth_state_valid: true
        })

        {:ok, session_conn, provider}

      {:error, reason, _message} ->
        Logger.error("Failed to create session after OAuth auth",
          provider: to_string(provider),
          reason: LogFormat.reason(reason)
        )

        log_social_auth(provider, false, conn, %{
          user_id: Map.get(user, :id),
          email: Map.get(user, :email),
          error_reason: "session_failed"
        })

        {:error, :session_failed, provider, conn}
    end
  end
end
