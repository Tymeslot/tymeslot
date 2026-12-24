defmodule Tymeslot.Auth.AccountTokens do
  @moduledoc """
  Lifecycle of the single-use tokens mailed to account holders: password
  reset, email verification, email change and an admin's invitation.

  Each purpose declares its lifetime once, here. The raw token only ever
  exists in the emailed link; the database stores its hash, stamped with the
  moment it was issued, and a token is valid while that stamp is younger than
  the purpose's lifetime.

    * `issue/3` mints a token and persists its hash
    * `fetch/3` resolves a raw token to its user, rejecting unknown, consumed
      and expired tokens
    * `consume/3` spends it
    * `release_expired_email_changes/1` frees the addresses held by expired
      email changes
  """

  alias Tymeslot.Auth.{SignupBrowser, UserSchema, UserTokenQueries}
  alias Tymeslot.Clock
  alias Tymeslot.Security.Token

  @type purpose :: :reset | :verification | :email_change | :invitation

  @ttl_seconds %{
    reset: 2 * 3600,
    verification: 24 * 3600,
    email_change: 24 * 3600,
    invitation: 7 * 24 * 3600
  }

  @issued_at_field %{
    reset: :reset_sent_at,
    verification: :verification_sent_at,
    email_change: :email_change_sent_at,
    invitation: :invitation_sent_at
  }

  @doc """
  How long a token of `purpose` stays valid after it is issued, in seconds.
  """
  @spec ttl_seconds(purpose()) :: pos_integer()
  def ttl_seconds(purpose), do: Map.fetch!(@ttl_seconds, purpose)

  @doc """
  Mints a token for `user` and persists its hash, replacing any earlier token
  of the same purpose.

  `attrs` carries what a purpose needs besides the token: `:browser` for
  verification (the id of the browser asking for the link, see
  `Tymeslot.Auth.SignupBrowser`), `:new_email` for an email change.

  Returns the updated user and the raw token to put in the emailed link.
  """
  @spec issue(purpose(), UserSchema.t(), map()) ::
          {:ok, UserSchema.t(), String.t()} | {:error, Ecto.Changeset.t()}
  def issue(purpose, %UserSchema{} = user, attrs \\ %{}) do
    token = mint(purpose, attrs)

    case persist(purpose, user, token, attrs) do
      {:ok, updated_user} -> {:ok, updated_user, token}
      {:error, _changeset} = error -> error
    end
  end

  defp mint(:verification, attrs), do: SignupBrowser.bind(Token.generate(), attrs[:browser])
  defp mint(_purpose, _attrs), do: Token.generate()

  defp persist(:reset, user, token, _attrs),
    do: UserTokenQueries.set_reset_token(user, token)

  defp persist(:verification, user, token, _attrs),
    do: UserTokenQueries.set_verification_token(user, token)

  defp persist(:email_change, user, token, %{new_email: new_email}),
    do: UserTokenQueries.request_email_change(user, new_email, token)

  defp persist(:invitation, user, token, _attrs),
    do: UserTokenQueries.set_invitation_token(user, token)

  @doc """
  Resolves a raw token to the user holding it.

  Pass `lock: true` inside a transaction to lock the user's row, so two
  concurrent consumers of the same token cannot both succeed.

  An expired token still names its user, so the caller can attribute the
  failure in the audit log without ever logging the token.
  """
  @spec fetch(purpose(), String.t(), keyword()) ::
          {:ok, UserSchema.t()}
          | {:error, :invalid_token}
          | {:error, :token_expired, UserSchema.t()}
  def fetch(purpose, token, opts \\ []) when is_binary(token) do
    case UserTokenQueries.get_user_by_token(purpose, token, opts) do
      {:error, :not_found} ->
        {:error, :invalid_token}

      {:ok, user} ->
        if expired?(purpose, user), do: {:error, :token_expired, user}, else: {:ok, user}
    end
  end

  @doc """
  Whether `user`'s token of `purpose` has outlived its lifetime. A token with
  no issue stamp counts as expired.
  """
  @spec expired?(purpose(), UserSchema.t()) :: boolean()
  def expired?(purpose, %UserSchema{} = user) do
    case Map.fetch!(user, Map.fetch!(@issued_at_field, purpose)) do
      nil ->
        true

      %DateTime{} = issued_at ->
        expires_at = DateTime.add(issued_at, ttl_seconds(purpose), :second)
        DateTime.compare(Clock.utc_now(), expires_at) != :lt
    end
  end

  @doc """
  Releases every email change whose link has expired, clearing its pending
  address so it no longer holds that address against other accounts.

  `filter` narrows the sweep to one address (`pending_email: address`) or one
  account (`user_id: id`). A change requested since its link expired carries
  a fresh stamp and is left alone. Returns how many accounts were cleared.
  """
  @spec release_expired_email_changes(keyword()) :: non_neg_integer()
  def release_expired_email_changes(filter \\ []) do
    issued_before =
      Clock.utc_now()
      |> DateTime.add(-ttl_seconds(:email_change), :second)
      |> DateTime.truncate(:second)

    UserTokenQueries.clear_email_changes_issued_before(issued_before, filter)
  end

  @doc """
  Spends the token `user` holds for `purpose`.

    * `:reset` sets the password from `attrs` (`:password`,
      `:password_confirmation`)
    * `:verification` marks the account verified
    * `:email_change` moves the pending email into place
    * `:invitation` marks the account verified and gives it its first way
      to sign in: the provider identity in `attrs` (`:provider` and the
      provider's ID column) when it carries a `:provider`, else the password
      from `attrs` (`:password`, `:password_confirmation`)

  A reset, an email change and an accepted invitation all change the
  account's credentials, so each also revokes every other outstanding
  credential token.
  """
  @spec consume(purpose(), UserSchema.t(), map()) ::
          {:ok, UserSchema.t()} | {:error, Ecto.Changeset.t()}
  def consume(purpose, user, attrs \\ %{})

  def consume(:reset, %UserSchema{} = user, attrs),
    do: UserTokenQueries.consume_reset_token(user, attrs)

  def consume(:verification, %UserSchema{} = user, _attrs),
    do: UserTokenQueries.consume_verification_token(user)

  def consume(:email_change, %UserSchema{} = user, _attrs),
    do: UserTokenQueries.confirm_email_change(user)

  def consume(:invitation, %UserSchema{} = user, %{provider: _provider} = attrs),
    do: UserTokenQueries.accept_invitation_with_identity(user, attrs)

  def consume(:invitation, %UserSchema{} = user, attrs),
    do: UserTokenQueries.accept_invitation(user, attrs)
end
