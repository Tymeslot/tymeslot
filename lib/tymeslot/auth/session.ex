defmodule Tymeslot.Auth.Session do
  @moduledoc """
  Sign-in sessions as the domain sees them: the session token and its row,
  who it belongs to, and revoking it (including disconnecting any live socket
  still bound to it).

  Carrying the token in the browser (the Plug session and its
  `live_socket_id`) is the web layer's job; see `TymeslotWeb.UserAuth`.
  """

  require Logger
  alias Tymeslot.Auth.{ErrorFormatter, UserQueries, UserSchema, UserSessionQueries}
  alias Tymeslot.Auth.OAuth.ProviderLogout
  alias Tymeslot.Auth.UserSessionSchema
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Repo
  alias Tymeslot.Security.{EncryptedString, Password, SecurityLogger, Token}
  alias TymeslotWeb.Endpoint

  @behaviour Tymeslot.Security.EncryptedStorage

  @session_ttl_hours 24

  @impl Tymeslot.Security.EncryptedStorage
  def encrypted_storage,
    do: {UserSessionSchema.__schema__(:source), EncryptedString.columns(UserSessionSchema)}

  @doc """
  Creates a session for `user_id`: stores a fresh token's row, authenticated
  as of now, records the sign-in as the user's latest activity, audits it, and
  returns the token. Call it only once the user has proved who they are; a
  session counts as a recent sign-in for `Tymeslot.Auth.RecentAuth`.

  ## Options
    - `:replacing` - the token of a session the same browser already
      carries. It is revoked (row deleted, live socket disconnected), so
      signing in again never leaves the previous token usable until it
      expires.
    - `:provider`, `:id_token` - the provider the user signed in with and the
      ID token it issued, if any, for signing out there too
      (`Tymeslot.Auth.OAuth.ProviderLogout`)
    - `:ip`, `:user_agent` - the client, for the audit entry
  """
  @spec create_session(pos_integer(), keyword()) ::
          {:ok, String.t()} | {:error, :session_creation_failed, String.t()}
  def create_session(user_id, opts \\ []) do
    token = Token.generate()

    user_id
    |> insert_session(token, ProviderLogout.sign_in(opts[:provider], opts[:id_token]))
    |> finish_sign_in(user_id, token, opts)
  end

  @doc """
  `create_session/2` for a sign-in with a password, already verified against
  `user.password_hash`.

  The password may have been changed since it was verified, and changing it
  ends every session of the account. So the session is only created while the
  password is still the account's, decided under the row lock a change takes:
  either this sees the new password, or the change sees this session and ends
  it. A password that is no longer the account's is answered, and audited, as
  a wrong one.
  """
  @spec create_password_session(UserSchema.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :session_creation_failed | :invalid_password, String.t()}
  def create_password_session(%UserSchema{id: user_id} = user, password, opts \\ []) do
    token = Token.generate()

    result =
      Repo.transaction(fn ->
        with {:ok, stored} <- UserQueries.get_user_for_update(user_id),
             :ok <- ensure_still_password(stored, user, password),
             {:ok, session} <- insert_session(user_id, token) do
          session
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:error, reason} when reason in [:password_changed, :not_found] ->
        refuse_password(user, opts)

      result ->
        finish_sign_in(result, user_id, token, opts)
    end
  end

  # The hash alone can change without the password: a login replaces an
  # outdated one (`Tymeslot.Auth.PasswordUpgrade`).
  defp ensure_still_password(%{password_hash: hash}, %{password_hash: hash}, _password)
       when is_binary(hash),
       do: :ok

  defp ensure_still_password(%{password_hash: hash}, _verified, password) when is_binary(hash),
    do: if(Password.verify_password(password, hash), do: :ok, else: {:error, :password_changed})

  defp ensure_still_password(_no_password, _verified, _password), do: {:error, :password_changed}

  defp refuse_password(user, opts) do
    SecurityLogger.log_authentication_attempt(
      user.email,
      false,
      "password_changed",
      Map.put(audit_details(opts), :user_id, user.id)
    )

    {:error, :invalid_password, ErrorFormatter.format_auth_error(:invalid_password)}
  end

  defp insert_session(user_id, token, sign_in \\ %{}) do
    expires_at =
      DateTime.truncate(DateTime.add(DateTime.utc_now(), @session_ttl_hours, :hour), :second)

    # Every session is created by a sign-in, so it starts authenticated.
    authenticated_at = DateTime.truncate(Clock.utc_now(), :second)

    UserSessionQueries.create_session(user_id, token, expires_at, authenticated_at, sign_in)
  end

  defp finish_sign_in({:ok, _session}, user_id, token, opts) do
    revoke_token(opts[:replacing])

    # Record login as the user's most recent activity (inactivity tracking).
    UserQueries.touch_last_active_at(user_id)
    SecurityLogger.log_session_event("created", user_id, token, audit_details(opts))
    {:ok, token}
  end

  defp finish_sign_in({:error, changeset}, _user_id, _token, _opts) do
    Logger.error("Failed to create session", error: LogFormat.reason(changeset))
    {:error, :session_creation_failed, "Failed to create session"}
  end

  @doc """
  The `live_socket_id` topic a browser carrying `token` joins, so revoking the
  session can force its socket closed.

  It is derived from the token *hash*, so it can be reconstructed at
  revocation time, which only has the stored hash. The web layer writes it
  into the signed session cookie once, when the session is created, and never
  recomputes it; see the caveat on `live_socket_topic/1` for the resulting
  pre-deploy live-socket gap.
  """
  @spec live_socket_id(String.t()) :: String.t()
  def live_socket_id(token) when is_binary(token),
    do: token |> Token.hash_token() |> live_socket_topic()

  @doc """
  The user a session token belongs to, or `nil` when it no longer maps to a
  live session row (expired, revoked, or never valid).
  """
  @spec get_user_by_token(String.t() | nil) :: UserSchema.t() | nil
  def get_user_by_token(token) when is_binary(token),
    do: UserSessionQueries.get_user_by_session_token(token)

  def get_user_by_token(_token), do: nil

  @doc """
  Ends the session `token` names: audits it, deletes its row and disconnects
  any live socket bound to it. A `nil` token is a no-op.

  `opts` carries the client (`:ip`, `:user_agent`) for the audit entry.
  """
  @spec delete_session(String.t() | nil, keyword()) :: :ok
  def delete_session(token, opts \\ [])

  def delete_session(nil, _opts), do: :ok

  def delete_session(token, opts) when is_binary(token) do
    case UserSessionQueries.get_user_by_session_token(token) do
      %{id: user_id} ->
        SecurityLogger.log_session_event("deleted", user_id, token, audit_details(opts))

      _other ->
        nil
    end

    revoke_token(token)
  end

  @doc """
  Deletes every session row of a user and returns their token hashes, for the
  flows that end all sessions at once (a password reset or change, an email
  change, a deletion request).

  Call it inside the transaction that makes the change, so no crash between the
  two leaves the old sessions valid, and pass the hashes to
  `disconnect_sessions/2` once it has committed: without that, a revoked
  session keeps working on an already-connected LiveView socket until it next
  reconnects.
  """
  @spec delete_session_rows(integer()) :: [String.t()]
  def delete_session_rows(user_id), do: UserSessionQueries.delete_user_sessions(user_id)

  @doc """
  Disconnects the live sockets bound to the given token hashes.

  `leave_connected: token` spares that session's socket, so the LiveView that
  asked for the revocation can still deliver its own redirect; its row is gone
  like the others', so it is unusable from the next request on.
  """
  @spec disconnect_sessions([String.t()], keyword()) :: :ok
  def disconnect_sessions(hashes, opts \\ []) do
    spared_hash = spared_hash(Keyword.get(opts, :leave_connected))

    hashes
    |> Enum.reject(&(&1 == spared_hash))
    |> Enum.each(&disconnect_session_hash/1)

    :ok
  end

  defp spared_hash(token) when is_binary(token), do: Token.hash_token(token)
  defp spared_hash(_none), do: nil

  @doc """
  Force-disconnects any live socket bound to the given session token hash by
  broadcasting a "disconnect" event on its `live_socket_id` topic.

  Takes the SHA-256 hash of the session token (the socket's topic is derived
  from the hash). Callers that delete the session row inside a database
  transaction must invoke this only after the transaction has committed —
  disconnecting a socket whose revocation later rolls back would be incorrect.
  """
  @spec disconnect_session_hash(String.t()) :: :ok
  def disconnect_session_hash(token_hash) when is_binary(token_hash) do
    Endpoint.broadcast(live_socket_topic(token_hash), "disconnect", %{})
    :ok
  end

  # Deletes one session row and disconnects any live socket bound to it.
  defp revoke_token(nil), do: :ok

  defp revoke_token(token) when is_binary(token) do
    UserSessionQueries.delete_session_by_token(token)
    disconnect_session_hash(Token.hash_token(token))
  end

  # The `live_socket_id` topic a connected socket is subscribed to, derived from
  # its session token *hash* so revocation (which only has the stored hash) can
  # reconstruct the same topic. Broadcasting "disconnect" here closes the socket.
  #
  # DEPLOY-WINDOW CAVEAT: `live_socket_id` is written into the signed session
  # cookie once, at sign-in, and is never recomputed for the life of
  # that cookie. Sessions issued *before* this hash-based topic shipped carry a
  # `live_socket_id` computed from the old (plaintext-derived) scheme, so
  # broadcasting to the new hash topic will not reach their sockets — a
  # password/email change or logout won't force-close them. Those stale
  # sessions still get cleared correctly on their *next* HTTP request once
  # their `user_sessions` row is revoked (`get_user_by_token/1` will fail to
  # resolve the deleted row), so the gap is a live-socket-disconnect miss only,
  # bounded by the 24h session validity window, not a permanent security hole.
  defp live_socket_topic(token_hash), do: "users_sessions:#{Base.url_encode64(token_hash)}"

  defp audit_details(opts), do: %{ip_address: opts[:ip], user_agent: opts[:user_agent]}
end
