defmodule Tymeslot.Auth.PasswordUpgrade do
  @moduledoc """
  Moves an account to the current password hash (`Tymeslot.Security.Password`)
  when its owner signs in or confirms their identity
  (`Tymeslot.Auth.RecentAuth.confirm_password/4`). Both prove the password,
  and only then is the plaintext there to hash again.

  Requesting an email change or an account deletion proves the password too,
  but leaves the hash alone: the next sign-in replaces it.

  The password itself does not change, so nothing a password change does
  happens: sessions, reset links and pending email changes stay valid, and
  nothing is audited or mailed.
  """

  alias Tymeslot.Auth.{UserQueries, UserSchema}
  alias Tymeslot.Security.Password

  @doc """
  Replaces `user`'s stored hash if it is an outdated one. Call it only once
  `password` has been verified against that hash.

  Call it only where success is already visible to the caller: the extra hash
  takes time, which would otherwise reveal that the password was right.
  """
  @spec upgrade(UserSchema.t(), String.t()) :: :ok
  def upgrade(%UserSchema{id: id, password_hash: hash}, password) do
    case Password.rehash(password, hash) do
      {:ok, new_hash} -> UserQueries.replace_password_hash(id, hash, new_hash)
      :current -> :ok
    end
  end
end
