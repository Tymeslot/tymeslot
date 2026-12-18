defmodule Tymeslot.EmailSending.Microsoft.Tokens do
  @moduledoc """
  The access token a connected Microsoft account sends with, refreshed when it
  is about to expire.

  A send loads its token before its own deadline starts, so the wait here is
  bounded separately: a short wait for a refresh already running, and a
  request that gives up long before the client's defaults would.
  `budget_ms/0` is the sum, which email jobs count for every recipient.

  A grant Microsoft no longer honours (the owner withdrew it, changed their
  password, or an administrator did) is `{:error, :reconnect_required}`: only
  the owner connecting the account again brings it back.
  """

  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Shared.OAuth.{Refresh, TokenEndpoint}
  alias Tymeslot.Integrations.Shared.ReauthHandling

  require Logger

  @lock_timeout_ms 5_000
  @http_options [
    connect_options: [timeout: 2_000],
    receive_timeout: 8_000,
    request_timeout: 8_000,
    redirect: false
  ]

  @typedoc """
  `fresh?` is whether Microsoft issued the token just now, so that refusing it
  cannot be a matter of its age.
  """
  @type token :: %{access_token: String.t(), fresh?: boolean()}
  @type error ::
          :reconnect_required
          | :provider_unavailable
          | :connection_unavailable
          | :settings_changed

  @doc "HTTP options bounding one request to the token endpoint."
  @spec http_options() :: keyword()
  def http_options, do: @http_options

  @doc "The longest `fetch/1` may take, in milliseconds."
  @spec budget_ms() :: pos_integer()
  def budget_ms, do: @lock_timeout_ms + HTTPClient.request_budget_ms(:post, @http_options)

  @doc "A usable access token for the stored `identity`, at the revision given."
  @spec fetch(SendingIdentitySchema.t()) :: {:ok, token()} | {:error, error()}
  def fetch(%SendingIdentitySchema{} = identity) do
    case current_token(identity) do
      {:ok, token} -> {:ok, token}
      :none -> refresh(identity)
    end
  end

  defp current_token(identity) do
    with true <- Refresh.valid?(identity.token_expires_at),
         {:ok, token} <- decrypt(identity, :access_token) do
      {:ok, %{access_token: token, fresh?: false}}
    else
      _expired_or_unreadable -> :none
    end
  end

  defp refresh(%{id: id, revision: revision}) do
    hooks = %{
      fetch: fn -> reload(id, revision) end,
      valid?: &match?({:ok, _token}, current_token(&1)),
      already_valid: &current_token/1,
      refresh: &request_refresh/1,
      persist: &persist/2
    }

    case Refresh.run(Refresh.lock_key(:email_sending, id), hooks, lock_timeout: @lock_timeout_ms) do
      {:ok, _token} = ok ->
        ok

      {:error, reason} when reason in [:lock_timeout, :lock_manager_not_started] ->
        {:error, :connection_unavailable}

      {:error, _reason} = error ->
        error
    end
  end

  defp reload(id, revision) do
    case SendingIdentityQueries.get_revision(id, revision) do
      nil -> {:error, :settings_changed}
      identity -> {:ok, identity}
    end
  end

  defp request_refresh(identity) do
    with {:ok, refresh_token} <- decrypt(identity, :refresh_token),
         {:ok, tokens} <- refresh_grant(refresh_token, identity) do
      {:ok, tokens}
    else
      :none ->
        Logger.warning("Microsoft sending tokens cannot be decrypted", user_id: identity.user_id)
        {:error, :reconnect_required}

      {:error, error} ->
        {:error, refresh_error(error)}
    end
  end

  defp refresh_grant(refresh_token, identity) do
    TokenEndpoint.refresh_grant(
      MicrosoftConfig,
      refresh_token,
      MicrosoftConfig.sending_scope(),
      http_options: @http_options,
      log_context: [user_id: identity.user_id, provider: :outlook]
    )
  end

  # Anything but a dead grant (an outage, a client secret that expired) is
  # not the owner's to fix, and may pass.
  defp refresh_error(error) do
    message = TokenEndpoint.error_message(:refresh, error)

    if ReauthHandling.rejection_cause(message) == :expired_grant,
      do: :reconnect_required,
      else: :provider_unavailable
  end

  defp persist(identity, tokens) do
    columns = SendingIdentitySchema.token_columns(identity, tokens)

    case SendingIdentityQueries.store_tokens(identity, columns) do
      :ok -> {:ok, %{access_token: tokens.access_token, fresh?: true}}
      {:error, :stale} -> {:error, :settings_changed}
    end
  end

  defp decrypt(identity, field) do
    case SendingIdentitySchema.decrypt_token(identity, field) do
      {:ok, token} when is_binary(token) and token != "" -> {:ok, token}
      _missing_or_unreadable -> :none
    end
  end
end
