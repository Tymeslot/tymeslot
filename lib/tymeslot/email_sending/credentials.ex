defmodule Tymeslot.EmailSending.Credentials do
  @moduledoc """
  What a transport needs to send as an identity: its server and decrypted
  credentials, or a connected account's access token. A runtime value only,
  never persisted, logged or put in an email.
  """

  alias Tymeslot.EmailSending.Microsoft.Tokens
  alias Tymeslot.EmailSending.SendingIdentitySchema

  @doc """
  The transport settings of `identity`, a stored row or a candidate not yet
  saved. A submitted credential wins; a blank one falls back to the stored
  value, which the changeset has already cleared when the server changed.

  A connected account's token is refreshed first when it has run out, which
  takes up to `budget_ms/0`.
  """
  @spec load(SendingIdentitySchema.t()) :: {:ok, map()} | {:error, atom()}
  def load(%SendingIdentitySchema{method: :microsoft} = identity) do
    with {:ok, token} <- Tokens.fetch(identity), do: {:ok, Map.put(token, :method, :microsoft)}
  end

  def load(%SendingIdentitySchema{method: :smtp} = identity) do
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

  @doc "The longest `load/1` may take, in milliseconds."
  @spec budget_ms() :: pos_integer()
  defdelegate budget_ms(), to: Tokens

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
