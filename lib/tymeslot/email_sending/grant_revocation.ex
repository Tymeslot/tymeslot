defmodule Tymeslot.EmailSending.GrantRevocation do
  @moduledoc """
  Withdraws the access Google gave a sending identity, once Tymeslot has no
  more use for it.

  Google keeps one grant per Google account and app. Revoking a sending token
  therefore also ends every calendar and Google Meet connected through that
  account, by any Tymeslot user, so who else holds the grant decides:

    * an identity deleted or replaced by its owner is revoked only when
      nothing else holds the grant, their own calendar and Meet included;
    * an account being deleted takes its own calendar and Meet with it, so
      only other users' connections keep the grant;
    * the operator's purge (`CredentialPurge`) revokes it regardless.

  Microsoft offers no way to revoke a single app's access, and an SMTP
  password is the owner's to change, so only Google identities are affected.
  """

  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Infrastructure.BestEffort
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Shared.OAuth.GoogleTokenRevocation
  alias Tymeslot.Integrations.Shared.OAuth.GrantSharing

  @doc """
  Revokes the grant of `identity`, which its owner has deleted or replaced.

  Google is called in the background and a failure is only logged: the change
  is made, and the token is gone from Tymeslot either way.
  """
  @spec release(SendingIdentitySchema.t()) :: :ok
  def release(%SendingIdentitySchema{method: :google} = identity) do
    if not GrantSharing.held_elsewhere?(holder(identity)) do
      {:ok, _pid} =
        Tasks.start_child(Tymeslot.TaskSupervisor, fn ->
          BestEffort.run(
            :revoke_grant,
            fn -> revoke(identity) end,
            "Google access of a removed sending account not withdrawn",
            user_id: identity.user_id
          )
        end)
    end

    :ok
  end

  def release(_identity), do: :ok

  @doc "Revokes the grant of a user whose account is being deleted."
  @spec revoke_for_deleted_account(pos_integer()) :: :ok | {:error, term()}
  def revoke_for_deleted_account(user_id) do
    case SendingIdentityQueries.get_for_user(user_id) do
      %SendingIdentitySchema{method: :google} = identity ->
        if GrantSharing.shared?(holder(identity)), do: :ok, else: revoke(identity)

      _no_grant ->
        :ok
    end
  end

  @doc """
  Revokes the grant of a Google `identity`, whoever else holds it.

  A token that no longer decrypts is a grant left unrevoked, so it is an
  error; an identity without tokens holds no grant.
  """
  @spec revoke(SendingIdentitySchema.t()) :: :ok | {:error, term()}
  def revoke(%SendingIdentitySchema{method: :google} = identity) do
    case SendingIdentitySchema.decrypt_token(identity, :refresh_token) do
      {:ok, token} when is_binary(token) -> GoogleTokenRevocation.revoke(token)
      {:ok, nil} when is_nil(identity.refresh_token_encrypted) -> :ok
      _unreadable -> {:error, :credentials_unavailable}
    end
  end

  defp holder(identity) do
    %{
      provider: "google",
      provider_account_id: identity.provider_account_id,
      user_id: identity.user_id
    }
  end
end
