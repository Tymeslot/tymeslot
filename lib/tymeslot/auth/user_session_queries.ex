defmodule Tymeslot.Auth.UserSessionQueries do
  @moduledoc """
  Query interface for user session operations.
  """
  import Ecto.Query, warn: false
  alias Tymeslot.Auth.{UserSchema, UserSessionSchema}
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token

  @doc """
  Creates a session for a user. The plaintext `token` is hashed before storage;
  only its hash is persisted. `authenticated_at` is when the user proved who
  they are for it; `nil` records no such moment. `sign_in` is what to keep of a
  provider sign-in (`Tymeslot.Auth.OAuth.ProviderLogout.sign_in/2`).
  """
  @spec create_session(integer(), String.t(), DateTime.t(), DateTime.t() | nil, map()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def create_session(user_id, token, expires_at, authenticated_at \\ nil, sign_in \\ %{}) do
    attrs =
      Map.merge(sign_in, %{
        user_id: user_id,
        token_hash: hash_token(token),
        expires_at: expires_at,
        authenticated_at: authenticated_at
      })

    %UserSessionSchema{}
    |> UserSessionSchema.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  The unexpired session `token` names, whoever it belongs to.
  """
  @spec get_live_session(String.t()) :: UserSessionSchema.t() | nil
  def get_live_session(token) when is_binary(token) do
    token_hash = Token.hash_token(token)

    Repo.one(
      from(s in UserSessionSchema,
        where: s.token_hash == ^token_hash and s.expires_at > ^DateTime.utc_now()
      )
    )
  end

  @doc """
  The unexpired session `token` names, if it belongs to `user_id`.
  """
  @spec get_live_session_for_user(String.t(), integer()) :: UserSessionSchema.t() | nil
  def get_live_session_for_user(token, user_id) when is_binary(token) and is_integer(user_id) do
    token_hash = Token.hash_token(token)

    Repo.one(
      from(s in UserSessionSchema,
        where:
          s.token_hash == ^token_hash and s.user_id == ^user_id and
            s.expires_at > ^DateTime.utc_now()
      )
    )
  end

  @doc """
  Records `at` as the moment the unexpired session `token` names, belonging to
  `user_id`, was last authenticated. Returns how many rows it updated (0 or 1).
  """
  @spec mark_authenticated(String.t(), integer(), DateTime.t()) :: non_neg_integer()
  def mark_authenticated(token, user_id, %DateTime{} = at)
      when is_binary(token) and is_integer(user_id) do
    token_hash = Token.hash_token(token)

    {count, _rows} =
      Repo.update_all(
        from(s in UserSessionSchema,
          where:
            s.token_hash == ^token_hash and s.user_id == ^user_id and
              s.expires_at > ^DateTime.utc_now()
        ),
        set: [authenticated_at: DateTime.truncate(at, :second)]
      )

    count
  end

  defp hash_token(token) when is_binary(token), do: Token.hash_token(token)
  defp hash_token(_token), do: nil

  @doc """
  Gets a user by session token. The plaintext `token` is hashed and matched
  against the stored hash.
  """
  @spec get_user_by_session_token(String.t()) :: Ecto.Schema.t() | nil
  def get_user_by_session_token(token) when is_binary(token) do
    token_hash = Token.hash_token(token)

    query =
      from(s in UserSessionSchema,
        join: u in UserSchema,
        on: s.user_id == u.id,
        where: s.token_hash == ^token_hash and s.expires_at > ^DateTime.utc_now(),
        select: u
      )

    Repo.one(query)
  end

  @doc """
  Deletes all sessions of a user and returns their token hashes, in one
  statement, so no session is deleted without being named.

  The hashes are what a live socket bound to a revoked session is disconnected
  by: its `live_socket_id` topic is derived from the token hash.
  """
  @spec delete_user_sessions(integer()) :: [String.t()]
  def delete_user_sessions(user_id) do
    query =
      from(s in UserSessionSchema,
        where: s.user_id == ^user_id,
        select: s.token_hash
      )

    {_count, hashes} = Repo.delete_all(query)
    hashes
  end

  @doc """
  Deletes a specific session by token. The plaintext `token` is hashed and
  matched against the stored hash.
  """
  @spec delete_session_by_token(String.t()) :: {non_neg_integer(), nil}
  def delete_session_by_token(token) when is_binary(token) do
    token_hash = Token.hash_token(token)

    query =
      from(s in UserSessionSchema,
        where: s.token_hash == ^token_hash
      )

    Repo.delete_all(query)
  end

  @doc """
  Cleans up expired sessions.
  """
  @spec cleanup_expired_sessions() :: {non_neg_integer(), nil}
  def cleanup_expired_sessions do
    query =
      from(s in UserSessionSchema,
        where: s.expires_at <= ^DateTime.utc_now()
      )

    Repo.delete_all(query)
  end
end
