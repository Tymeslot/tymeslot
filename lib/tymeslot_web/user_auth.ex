defmodule TymeslotWeb.UserAuth do
  @moduledoc """
  The browser's half of signing in: carrying the session token in the Plug
  session, and remembering an unverified account, or a social sign-up awaiting
  its emailed link, for the verify-email screen.

  The token itself, its row and its revocation belong to the domain
  (`Tymeslot.Auth.Session`); this module only moves them in and out of the
  signed session cookie.
  """

  import Plug.Conn

  alias Tymeslot.Auth
  alias Tymeslot.Auth.{Session, SocialAuthentication, UserSchema}
  alias TymeslotWeb.Helpers.ClientIP

  @user_token_key :user_token
  @sign_in_provider_key :sign_in_provider
  @signed_out_key :signed_out

  # How long the verify-email screen remembers what `put_unverified_user/3` or
  # `put_emailed_signup/4` stored for it.
  @unverified_ttl_seconds 30 * 60

  @type user_minimal :: %{required(:id) => pos_integer(), optional(atom()) => term()}
  @type unverified_user :: %{
          required(:id) => pos_integer(),
          required(:email) => String.t(),
          required(:email_sent) => boolean(),
          required(:timestamp) => integer()
        }
  @type emailed_signup :: %{
          required(:provider) => String.t(),
          required(:email) => String.t(),
          required(:email_sent) => boolean(),
          required(:timestamp) => integer()
        }
  @type delivery :: SocialAuthentication.delivery()

  @doc """
  Signs `user` in on this connection: creates a session (revoking one the
  connection already carried) and stores its token and `live_socket_id` in a
  renewed Plug session.

  A sign-in with a provider names it in `sign_in` (`:provider`, `:id_token`),
  so that signing out can end the provider's session too.

  Returns `{:ok, conn, token}` on success, or `{:error, reason, details}`.
  """
  @spec create_session(Plug.Conn.t(), user_minimal(), keyword()) ::
          {:ok, Plug.Conn.t(), String.t()} | {:error, atom(), String.t()}
  def create_session(%Plug.Conn{} = conn, %{id: user_id}, sign_in \\ []) do
    with {:ok, token} <- Session.create_session(user_id, sign_in ++ session_opts(conn)),
         do: {:ok, carry_token(conn, token, sign_in[:provider]), token}
  end

  @doc """
  `create_session/2` for a sign-in with `password`, already verified for
  `user`. `{:error, :invalid_password, message}` when it has stopped being the
  account's password since (`Session.create_password_session/3`).
  """
  @spec create_password_session(Plug.Conn.t(), UserSchema.t(), String.t()) ::
          {:ok, Plug.Conn.t(), String.t()} | {:error, atom(), String.t()}
  def create_password_session(%Plug.Conn{} = conn, %UserSchema{} = user, password) do
    with {:ok, token} <- Session.create_password_session(user, password, session_opts(conn)),
         do: {:ok, carry_token(conn, token, nil), token}
  end

  defp session_opts(conn),
    do: [replacing: get_session(conn, @user_token_key)] ++ ClientIP.request_opts(conn)

  # The provider is kept beside the token because it outlives it: an expired
  # token is dropped, and signing out must still end the provider's session.
  defp carry_token(conn, token, provider) do
    conn
    |> put_session(@user_token_key, token)
    |> put_session(@sign_in_provider_key, provider)
    |> put_session(:live_socket_id, Session.live_socket_id(token))
    |> delete_session(:emailed_signup)
    |> delete_session(@signed_out_key)
    |> configure_session(renew: true)
  end

  @doc """
  Where to send this browser so that signing out ends its session at the
  identity provider too, or `nil` when it has none to end. Ask before
  `delete_session/1`, which forgets it.
  """
  @spec provider_logout_url(Plug.Conn.t(), String.t()) :: String.t() | nil
  def provider_logout_url(conn, return_url) do
    Auth.provider_logout_url(
      get_session(conn, @user_token_key),
      get_session(conn, @sign_in_provider_key),
      return_url
    )
  end

  @doc """
  Signs the connection out: ends the session its token names, clears every
  key from the Plug session and renews its id.

  The session is cleared and renewed rather than dropped so that a flash put
  after this call still reaches the page the response redirects to; a dropped
  session discards it. All it then holds is the mark `signed_out?/1` reads.
  """
  @spec delete_session(Plug.Conn.t()) :: Plug.Conn.t()
  def delete_session(conn) do
    conn
    |> get_session(@user_token_key)
    |> Session.delete_session(ClientIP.request_opts(conn))

    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session(@signed_out_key, true)
  end

  @doc """
  Whether the last thing this browser did was sign out: true from
  `delete_session/1` until the next sign-in, in every tab. A session that
  expired or was revoked does not count, since nobody asked to leave.
  """
  @spec signed_out?(Plug.Conn.t()) :: boolean()
  def signed_out?(conn), do: get_session(conn, @signed_out_key) == true

  @doc """
  Resolves the signed-in user from a session map: a Plug session
  (`Plug.Conn.get_session/1`) or a LiveView mount session, both keyed by
  strings.

  Returns `nil` when the session carries no token, or when the token no
  longer maps to a live session row.
  """
  @spec user_from_session(map()) :: UserSchema.t() | nil
  def user_from_session(session), do: Session.get_user_by_token(session["user_token"])

  @doc """
  Remembers an unverified user in the Plug session, so the verify-email page
  can offer to resend their link. `delivery` is what became of the one just
  asked for, so the page doesn't announce an email that never went out.

  Only call this once the user has proved who they are: whoever holds this
  session can have the verification email resent, which rotates the pending
  link. `unverified_user_from_session/1` reads it back. It replaces a sign-up
  stored by `put_emailed_signup/4`.
  """
  @spec put_unverified_user(
          Plug.Conn.t(),
          %{
            required(:id) => pos_integer(),
            required(:email) => String.t(),
            optional(atom()) => term()
          },
          delivery()
        ) :: Plug.Conn.t()
  def put_unverified_user(conn, %{id: id, email: email}, delivery) do
    conn
    |> put_session(:unverified_user_id, id)
    |> put_session(:unverified_user_email, email)
    |> put_session(:unverified_email_sent, delivery == :sent)
    |> put_session(:unverified_session_timestamp, DateTime.to_unix(DateTime.utc_now()))
    |> delete_session(:emailed_signup)
  end

  @doc """
  Forgets the unverified user stored by `put_unverified_user/3`.
  """
  @spec clear_unverified_user(Plug.Conn.t()) :: Plug.Conn.t()
  def clear_unverified_user(conn) do
    conn
    |> delete_session(:unverified_user_id)
    |> delete_session(:unverified_user_email)
    |> delete_session(:unverified_email_sent)
    |> delete_session(:unverified_session_timestamp)
  end

  @doc """
  The unverified user stored by `put_unverified_user/3`, read from a session
  map, or `nil` when there is none or it is older than thirty minutes.
  """
  @spec unverified_user_from_session(map()) :: unverified_user() | nil
  def unverified_user_from_session(session) do
    with user_id when is_integer(user_id) <- session["unverified_user_id"],
         email when is_binary(email) <- session["unverified_user_email"],
         timestamp when is_integer(timestamp) <- session["unverified_session_timestamp"],
         true <- fresh?(timestamp) do
      %{
        id: user_id,
        email: email,
        email_sent: session["unverified_email_sent"] != false,
        timestamp: timestamp
      }
    else
      _other -> nil
    end
  end

  @doc """
  Remembers a social sign-up whose address was typed, so the verify-email page
  can show that address and offer to start again with the `provider` (its URL
  segment). `delivery` says whether a link went out, as for
  `put_unverified_user/3`. Replaces an unverified user stored by that function,
  whose address and resend are another account's.

  No account exists for the address, unless it was already taken, and nothing
  here may depend on which, `delivery` included: the session cookie is
  readable by its holder, and the page is drawn from this alone.
  """
  @spec put_emailed_signup(Plug.Conn.t(), String.t(), String.t(), delivery()) :: Plug.Conn.t()
  def put_emailed_signup(conn, provider, email, delivery) do
    conn
    |> clear_unverified_user()
    |> put_session(:emailed_signup, %{
      provider: provider,
      email: email,
      email_sent: delivery == :sent,
      timestamp: DateTime.to_unix(DateTime.utc_now())
    })
  end

  @doc """
  The sign-up stored by `put_emailed_signup/4`, read from a session map, or
  `nil` when there is none or it is older than thirty minutes.
  """
  @spec emailed_signup_from_session(map()) :: emailed_signup() | nil
  def emailed_signup_from_session(%{"emailed_signup" => %{timestamp: timestamp} = signup}),
    do: if(fresh?(timestamp), do: signup)

  def emailed_signup_from_session(_session), do: nil

  defp fresh?(timestamp),
    do: DateTime.to_unix(DateTime.utc_now()) - timestamp < @unverified_ttl_seconds
end
