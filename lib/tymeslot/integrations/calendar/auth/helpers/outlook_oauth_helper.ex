defmodule Tymeslot.Integrations.Calendar.Outlook.OAuthHelper do
  @moduledoc """
  Helper module for Outlook/Microsoft Calendar OAuth flow.

  This module provides functions to generate OAuth URLs and handle
  the OAuth callback for Microsoft Graph API integration.
  """

  @behaviour Tymeslot.Integrations.Calendar.Auth.OAuthHelperBehaviour

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CallbackPersistence
  alias Tymeslot.Integrations.Calendar.Outlook.Provider
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Shared.OAuth.IdToken
  alias Tymeslot.Integrations.Shared.OAuth.PendingFlow
  alias Tymeslot.Integrations.Shared.OAuth.ProviderHelpers
  alias Tymeslot.Integrations.Shared.OAuth.State
  alias Tymeslot.Integrations.Shared.OAuth.TokenEndpoint

  @doc """
  Generates the OAuth authorization URL for Microsoft/Outlook Calendar.

  ## Options
    - `:scope` — the scope to ask for, `MicrosoftConfig.scope/0` unless
      given. The state carries it, so the code exchange names the same one.
    - `:integration_id`, `:login_hint`, `:return_to` — as for
      `Tymeslot.Integrations.Calendar.OAuth.initiate/3`.
  """
  @impl Tymeslot.Integrations.Calendar.Auth.OAuthHelperBehaviour
  @spec authorization_url(pos_integer(), String.t(), keyword()) :: String.t()
  def authorization_url(user_id, redirect_uri, options \\ []) do
    integration_id = Keyword.get(options, :integration_id)
    login_hint = Keyword.get(options, :login_hint)
    return_to = Keyword.get(options, :return_to)
    scope = Keyword.get(options, :scope, MicrosoftConfig.scope())

    state =
      State.generate(user_id, MicrosoftConfig.state_secret(), integration_id,
        return_to: return_to,
        nonce: PendingFlow.nonce(options),
        scope: scope
      )

    params =
      Map.merge(
        %{
          client_id: MicrosoftConfig.client_id!(),
          redirect_uri: redirect_uri,
          response_type: "code",
          scope: scope,
          state: state,
          response_mode: "query",
          prompt: "select_account"
        },
        PendingFlow.challenge_params(options)
      )

    ProviderHelpers.build_authorization_url(MicrosoftConfig.authorize_url(), params, login_hint)
  end

  @doc """
  Handles the OAuth callback for the user `state` (already verified) names,
  and creates or updates their calendar integration.

  A flow that asked for shared calendars and came back without them still
  stores the new tokens, and returns `{:error, :shared_calendars_not_offered}`
  for a personal Microsoft account, which is never granted them, else
  `{:error, :shared_calendars_not_granted}`, so the host is told why the
  upgrade did not take.
  """
  @impl Tymeslot.Integrations.Calendar.Auth.OAuthHelperBehaviour
  @spec handle_callback(String.t(), String.t(), State.validated()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, Tymeslot.Integrations.Calendar.Auth.OAuthHelperBehaviour.callback_error()}
  def handle_callback(
        code,
        redirect_uri,
        %{user_id: user_id, integration_id: integration_id} = flow
      ) do
    scope = flow[:scope] || MicrosoftConfig.scope()

    with {:ok, tokens} <-
           exchange_code_for_tokens(code, redirect_uri,
             code_verifier: flow[:code_verifier],
             scope: scope
           ),
         {:ok, integration} <-
           CallbackPersistence.upsert(
             "outlook",
             user_id,
             integration_id,
             with_account(tokens, user_id)
           ) do
      enqueue_initial_sync(integration)
      ensure_shared_calendars_granted(integration, scope)
    end
  end

  # Microsoft never grants a personal account the shared-calendars scope, so
  # its refusal is reported apart from a work account's, whose administrator
  # can approve it.
  defp ensure_shared_calendars_granted(integration, requested_scope) do
    cond do
      not Provider.shared_calendars_granted?(requested_scope) or
          Provider.shared_calendars_granted?(integration.oauth_scope) ->
        {:ok, integration}

      Provider.personal_account?(integration) ->
        {:error, :shared_calendars_not_offered}

      true ->
        {:error, :shared_calendars_not_granted}
    end
  end

  defp enqueue_initial_sync(integration) do
    # The worker already owns this path: a nil `graph_delta_link` makes it
    # bootstrap a delta baseline and opportunistically register the Graph
    # subscription. Enqueueing rather than seeding inline buys retries, and
    # keeps the OAuth callback free of a fire-and-forget supervised task. A
    # sync that failed on the old tokens may be waiting out its backoff, and
    # the request brings it forward.
    case SyncSchedule.request_sync(integration) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to enqueue initial Outlook Calendar sync",
          integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        :ok
    end
  end

  @doc """
  Exchanges authorization code for access and refresh tokens.

  `opts[:scope]` must be the scope the authorisation request asked for
  (`MicrosoftConfig.scope/0` unless given): Microsoft rejects an exchange
  naming more, and it stands in for the granted scope when the response names
  none.
  """
  @impl Tymeslot.Integrations.Calendar.Auth.OAuthHelperBehaviour
  @spec exchange_code_for_tokens(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def exchange_code_for_tokens(code, redirect_uri, opts \\ []) do
    scope = Keyword.get(opts, :scope, MicrosoftConfig.scope())

    with {:ok, client_id} <- MicrosoftConfig.fetch_client_id(),
         {:ok, client_secret} <- MicrosoftConfig.fetch_client_secret() do
      body =
        PendingFlow.verifier_param(opts, %{
          code: code,
          client_id: client_id,
          client_secret: client_secret,
          redirect_uri: redirect_uri,
          grant_type: "authorization_code",
          scope: scope
        })

      case TokenEndpoint.exchange_code(MicrosoftConfig.token_url(), body,
             fallback_scope: scope,
             log_context: [provider: :outlook]
           ) do
        {:ok, tokens} -> {:ok, tokens}
        {:error, error} -> {:error, TokenEndpoint.error_message(:exchange, error)}
      end
    end
  end

  # Private functions

  # The provider account the tokens belong to, from the id token's object id,
  # so a reconnect finds the integration already connected to that account,
  # and its tenant, which says whether it is a personal Microsoft account.
  defp with_account(tokens, user_id) do
    {provider_account_id, provider_account_email, provider_tenant_id} =
      case IdToken.decode(tokens[:id_token]) do
        {:ok, claims} ->
          {claims.oid, claims.email, claims.tid}

        {:error, reason} ->
          if tokens[:id_token] do
            Logger.warning(
              "Failed to decode Outlook id_token — account dedup falling back to legacy match",
              user_id: user_id,
              reason: LogFormat.reason(reason)
            )
          end

          {nil, nil, nil}
      end

    Map.merge(tokens, %{
      provider_account_id: provider_account_id,
      provider_account_email: provider_account_email,
      provider_tenant_id: provider_tenant_id
    })
  end
end
