defmodule Tymeslot.EmailSending.Credentials do
  @moduledoc """
  What a transport needs to send as an identity: its server and decrypted
  credentials. A runtime value only, never persisted, logged or put in an
  email.
  """

  alias Tymeslot.EmailSending.SendingIdentitySchema

  @doc """
  The transport settings of `identity`, a stored row or a candidate not yet
  saved. A submitted credential wins; a blank one falls back to the stored
  value, which the changeset has already cleared when the server changed.
  """
  @spec load(SendingIdentitySchema.t()) :: {:ok, map()} | {:error, atom()}
  def load(%SendingIdentitySchema{} = identity) do
    with {:ok, username} <- credential(identity, :username),
         {:ok, password} <- credential(identity, :password) do
      {:ok,
       %{
         host: identity.host,
         port: identity.port,
         security: identity.security,
         username: username,
         password: password
       }}
    end
  end

  defp credential(identity, field) do
    case Map.fetch!(identity, field) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _blank -> stored_credential(identity, field)
    end
  end

  defp stored_credential(identity, field) do
    case SendingIdentitySchema.decrypt_credential(identity, field) do
      {:ok, plaintext} when is_binary(plaintext) and plaintext != "" -> {:ok, plaintext}
      _unavailable -> {:error, :credentials_unavailable}
    end
  end
end
