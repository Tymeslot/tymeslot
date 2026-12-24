defmodule Tymeslot.EmailSending.AccountConnection do
  @moduledoc """
  Connects the Google or Microsoft account a user's booking emails are sent
  from.

  `start/3` returns the provider's consent page, asking for permission to send
  and to see whose account it is, and nothing else. `complete/4` takes the
  code the provider sends back with, sends a test message through the account,
  and only then saves it, switched on, in place of whatever identity the owner
  had. A connection that fails at any point leaves that identity as it was.

  A connection needs what testing an SMTP server needs: a verified owner with
  access to the feature who acknowledged how custom sending works, and a
  recent sign-in. The sign-in is checked at the start; the callback can only
  finish a flow that started, once, for the same user.

  What differs per provider is its `AccountProvider`.
  """

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema

  alias Tymeslot.EmailSending.{
    Access,
    AccountProvider,
    Changes,
    SendingIdentityQueries,
    SendingIdentitySchema,
    Settings,
    TestMessage,
    Tokens
  }

  alias Tymeslot.Integrations.Shared.OAuth.{PendingFlow, ProviderHelpers, State, TokenEndpoint}
  alias Tymeslot.Integrations.Shared.OAuthConfig
  alias Tymeslot.Utils.UrlBuilder

  @max_name_bytes 255

  @doc """
  The provider's page where `user` chooses an account and allows Tymeslot to
  send as it. `opts` carries the browser's `:session_token`.

  Reconnecting suggests the account already connected.
  """
  @spec start(AccountProvider.method(), UserSchema.t(), keyword()) ::
          {:ok, String.t()} | {:error, atom()}
  def start(method, user, opts) do
    with {:ok, owner} <- Access.acknowledged_owner(user),
         :ok <- Access.require_method(method),
         :ok <- Changes.require_recent_auth("updated", owner.id, opts),
         {:ok, flow} <- start_flow(method, owner.id) do
      {:ok, authorization_url(method, owner.id, flow)}
    end
  end

  @doc """
  Finishes the flow `state` belongs to: connects the account `code` was
  issued for, once a test message has gone out through it.
  """
  @spec complete(AccountProvider.method(), String.t(), String.t(), UserSchema.t()) ::
          {:ok, Settings.t()} | {:error, term()}
  def complete(method, code, state, %UserSchema{id: user_id} = user) do
    provider = AccountProvider.module(method)

    with {:ok, validated} <- State.verify(state, method, user_id),
         {:ok, verifier} <- PendingFlow.consume(validated[:nonce], user_id, provider.flow()),
         {:ok, owner} <- Access.acknowledged_owner(user),
         :ok <- Access.require_method(method),
         settings = stored_settings(owner.id),
         {:ok, tokens} <- exchange_code(method, provider, code, verifier),
         :ok <- require_granted(provider, tokens),
         {:ok, account} <- provider.account(tokens) do
      connect(method, owner, settings, account, tokens)
    end
  end

  defp connect(method, owner, settings, account, tokens) do
    changeset =
      SendingIdentitySchema.connection_changeset(
        settings,
        method,
        Map.merge(tokens, %{account | name: sender_name(account)})
      )

    # The candidate names the account's own address, so one that does not
    # validate is an account without a mailbox to send from.
    with {:ok, candidate} <- valid_candidate(changeset),
         token = %{method: method, access_token: tokens.access_token, fresh?: true},
         {:ok, _receipt} <- TestMessage.deliver(owner, candidate, token),
         {:ok, saved} <- save(settings, changeset) do
      {:ok, Settings.from_schema(saved)}
    end
  end

  defp valid_candidate(changeset) do
    case Changeset.apply_action(changeset, :validate) do
      {:ok, candidate} -> {:ok, candidate}
      {:error, _changeset} -> {:error, :no_mailbox}
    end
  end

  # An identity another tab saved or deleted during the test wins, whether it
  # shows as a changed revision or as the owner's one row already existing.
  defp save(settings, changeset) do
    case Changes.save_tested(settings, changeset) do
      {:error, %Changeset{}} -> {:error, :stale}
      result -> result
    end
  end

  defp stored_settings(user_id) do
    SendingIdentityQueries.get_for_user(user_id) || %SendingIdentitySchema{user_id: user_id}
  end

  defp start_flow(method, user_id) do
    case PendingFlow.start(user_id, AccountProvider.module(method).flow()) do
      {:ok, flow} -> {:ok, flow}
      {:error, %Changeset{}} -> {:error, :connect_failed}
    end
  end

  defp authorization_url(method, user_id, flow) do
    provider = AccountProvider.module(method)
    options = [pkce: flow]

    state =
      State.generate(user_id, OAuthConfig.fetch!(method, :state_secret), nil,
        nonce: PendingFlow.nonce(options)
      )

    params =
      %{
        client_id: OAuthConfig.fetch!(method, :client_id),
        redirect_uri: redirect_uri(provider),
        response_type: "code",
        scope: provider.sending_scope(),
        state: state
      }
      |> Map.merge(provider.authorize_params())
      |> Map.merge(PendingFlow.challenge_params(options))

    ProviderHelpers.build_authorization_url(
      provider.config().authorize_url(),
      params,
      login_hint(method, stored_settings(user_id))
    )
  end

  # An address at one provider is no hint to the other.
  defp login_hint(method, %{method: method, provider_account_email: email}), do: email
  defp login_hint(_method, _settings), do: nil

  defp exchange_code(method, provider, code, verifier) do
    with {:ok, client_id} <- OAuthConfig.fetch(method, :client_id),
         {:ok, client_secret} <- OAuthConfig.fetch(method, :client_secret),
         body =
           token_request(provider, verifier, %{
             code: code,
             client_id: client_id,
             client_secret: client_secret
           }),
         {:ok, tokens} <-
           TokenEndpoint.exchange_code(provider.config().token_url(), body,
             http_options: Tokens.http_options(),
             log_context: [provider: method]
           ) do
      {:ok, tokens}
    else
      {:error, _reason} -> {:error, :connect_failed}
    end
  end

  defp token_request(provider, verifier, params) do
    params =
      Map.merge(params, %{redirect_uri: redirect_uri(provider), grant_type: "authorization_code"})

    params =
      case provider.token_scope() do
        nil -> params
        scope -> Map.put(params, :scope, scope)
      end

    PendingFlow.verifier_param([code_verifier: verifier], params)
  end

  # An owner, or their organisation, can grant less than was asked for.
  # Without a refresh token the connection would end within the hour.
  defp require_granted(provider, %{refresh_token: refresh_token, scope: scope}) do
    if is_binary(refresh_token) and is_binary(scope) and provider.send_granted?(scope),
      do: :ok,
      else: {:error, :permission_not_granted}
  end

  # The name is the account's own. It may hold anything the provider allows,
  # so it is brought within what a From header takes.
  defp sender_name(%{name: name, email: email}) do
    cleaned =
      (name || "")
      |> String.replace(~r/[\x00-\x1F\x7F]/u, " ")
      |> String.byte_slice(0, @max_name_bytes)
      |> String.trim()

    if cleaned == "", do: email, else: cleaned
  end

  defp redirect_uri(provider), do: UrlBuilder.build_url(provider.callback_path())
end
