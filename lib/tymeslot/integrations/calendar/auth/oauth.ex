defmodule Tymeslot.Integrations.Calendar.OAuth do
  @moduledoc """
  OAuth helper functions for calendar providers (Google, Outlook).

  Every flow starts with a recent sign-in (`:session_token`, see
  `Tymeslot.Auth.RecentAuth`), reconnecting and widening scope included: a
  Google consent can connect whichever account the user picks, so none of
  them is bound to the account already connected. The callback needs no
  check of its own, since it completes only a flow started here.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.OAuthHelper, as: GoogleOAuthHelper
  alias Tymeslot.Integrations.Calendar.Google.Provider, as: GoogleProvider
  alias Tymeslot.Integrations.Calendar.IntegrationLookup
  alias Tymeslot.Integrations.Calendar.Outlook.OAuthHelper, as: OutlookOAuthHelper
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Shared.MicrosoftConfig
  alias Tymeslot.Integrations.Shared.OAuth.PendingFlow
  alias Tymeslot.Integrations.Shared.OAuth.State
  alias Tymeslot.Integrations.Shared.OAuthConfig
  alias Tymeslot.Utils.UrlBuilder

  @type user_id :: pos_integer()

  @typedoc "A calendar provider that authenticates over OAuth."
  @type provider :: :google | :outlook

  # `label` names the provider in operator-facing errors; `config` is the
  # OAuth client whose credentials and state secret its flow uses; `url_helper`
  # is the application key that can swap the helper building authorisation
  # URLs for a test double. The callback exchange goes to `helper` directly:
  # those doubles implement only the URL half of the flow.
  @providers %{
    google: %{
      label: "Google",
      config: :google,
      helper: GoogleOAuthHelper,
      url_helper: :google_calendar_oauth_helper
    },
    outlook: %{
      label: "Outlook",
      config: :microsoft,
      helper: OutlookOAuthHelper,
      url_helper: :outlook_calendar_oauth_helper
    }
  }

  @doc """
  Starts `provider`'s OAuth flow for `user_id` (a single-use PKCE flow, see
  `Tymeslot.Integrations.Shared.OAuth.PendingFlow`) and returns the
  authorisation URL to send the browser to, or an error naming what an
  operator has to configure.

  ## Options
    - `:session_token` — the acting browser's session token; without a
      recent sign-in the answer is `{:error, :reauthentication_required}`
    - `:return_to` — relative path to redirect to after the OAuth callback
    - `:login_hint`, `:integration_id` — target the account already
      connected when reconnecting
    - `:scope` — Outlook only: the scope to ask for, if not the one a new
      connection asks for
  """
  @spec initiate(provider(), user_id(), keyword()) ::
          {:ok, String.t()} | {:error, :reauthentication_required | String.t()}
  def initiate(provider, user_id, opts \\ []) when is_integer(user_id) do
    {session_token, opts} = Keyword.pop(opts, :session_token)

    with :ok <- Auth.require_recent_authentication(user_id, session_token) do
      start_flow(provider, user_id, opts)
    end
  end

  defp start_flow(provider, user_id, opts) do
    %{label: label} = Map.fetch!(@providers, provider)

    case PendingFlow.start(user_id, provider) do
      {:ok, flow} ->
        url_opts = Keyword.put(opts, :pkce, flow)
        {:ok, url_helper(provider).authorization_url(user_id, redirect_uri(provider), url_opts)}

      {:error, _changeset} ->
        {:error, "Failed to setup #{label} OAuth"}
    end
  rescue
    error ->
      %{label: label, config: config} = Map.fetch!(@providers, provider)
      {:error, OAuthConfig.setup_error_message(config, label, error)}
  end

  @doc """
  Completes an OAuth callback for `user_id`, the signed-in user: verifies the
  state was issued to that user, consumes the flow it names (once), exchanges
  the code with that flow's PKCE verifier, and creates or updates their
  calendar integration. Nothing is sent to the provider until the state and
  the flow have both checked out.
  """
  @spec complete(provider(), String.t(), String.t(), user_id()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, term()}
  def complete(provider, code, state, user_id) do
    %{config: config, helper: helper} = Map.fetch!(@providers, provider)

    with {:ok, validated} <- State.verify(state, config, user_id),
         {:ok, code_verifier} <- PendingFlow.consume(validated.nonce, user_id, provider) do
      helper.handle_callback(
        code,
        redirect_uri(provider),
        Map.put(validated, :code_verifier, code_verifier)
      )
    end
  end

  @doc """
  Starts the reconnection of one of `user_id`'s OAuth integrations and
  returns the authorisation URL.

  Google starts a fresh consent, matched to the integration by its account
  at the callback. Outlook reauthorises that integration, hinting its
  account, and asks for the scope it holds (see
  `Tymeslot.Integrations.Calendar.Outlook.Provider.reconnect_scope/1`), so
  repairing a connection never depends on consent to anything new. An
  integration that is not `user_id`'s is `{:error, :not_found}`. Takes
  `:session_token` as `initiate/3` does.
  """
  @spec initiate_reconnect(user_id(), pos_integer(), keyword()) ::
          {:ok, String.t()}
          | {:error, :not_found | :invalid_provider | :reauthentication_required | String.t()}
  def initiate_reconnect(user_id, integration_id, opts \\ [])
      when is_integer(user_id) and is_integer(integration_id) do
    with {:ok, integration} <-
           IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id) do
      reconnect(integration, user_id, Keyword.take(opts, [:session_token]))
    end
  end

  defp reconnect(%CalendarIntegrationSchema{provider: "google"}, user_id, opts),
    do: initiate(:google, user_id, opts)

  defp reconnect(%CalendarIntegrationSchema{provider: "outlook"} = integration, user_id, opts) do
    reauthorise_outlook(
      integration,
      user_id,
      OutlookProvider.reconnect_scope(integration),
      opts
    )
  end

  defp reconnect(_integration, _user_id, _opts), do: {:error, :invalid_provider}

  @doc """
  Starts the consent that grants one of `user_id`'s integrations the scope it
  lacks (see `needs_scope_upgrade?/1`) and returns the authorisation URL.

  Google starts a fresh consent. Outlook reauthorises that integration,
  hinting its account and asking for the shared calendars too, so the
  callback updates it in place and records the newly granted scope. An
  integration that is not `user_id`'s is `{:error, :not_found}`. Takes
  `:session_token` as `initiate/3` does.
  """
  @spec initiate_scope_upgrade(user_id(), pos_integer(), keyword()) ::
          {:ok, String.t()}
          | {:error, :not_found | :invalid_provider | :reauthentication_required | String.t()}
  def initiate_scope_upgrade(user_id, integration_id, opts \\ [])
      when is_integer(user_id) and is_integer(integration_id) do
    with {:ok, integration} <-
           IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id) do
      upgrade(integration, user_id, Keyword.take(opts, [:session_token]))
    end
  end

  defp upgrade(%CalendarIntegrationSchema{provider: "google"}, user_id, opts),
    do: initiate(:google, user_id, opts)

  defp upgrade(%CalendarIntegrationSchema{provider: "outlook"} = integration, user_id, opts),
    do: reauthorise_outlook(integration, user_id, MicrosoftConfig.calendar_scope(), opts)

  defp upgrade(_integration, _user_id, _opts), do: {:error, :invalid_provider}

  defp reauthorise_outlook(integration, user_id, scope, opts) do
    initiate(
      :outlook,
      user_id,
      [
        integration_id: integration.id,
        login_hint: integration.provider_account_email,
        scope: scope
      ] ++ opts
    )
  end

  @doc """
  Whether an OAuth integration's granted scope falls short of what Tymeslot
  can ask for: Google without event write access, Outlook without the
  calendars shared with the account. Never true for other providers.
  """
  @spec needs_scope_upgrade?(CalendarIntegrationSchema.t() | map()) :: boolean()
  def needs_scope_upgrade?(%{provider: "google"} = integration),
    do: GoogleProvider.needs_scope_upgrade?(integration)

  def needs_scope_upgrade?(%{provider: "outlook"} = integration),
    do: OutlookProvider.needs_scope_upgrade?(integration)

  def needs_scope_upgrade?(_integration), do: false

  # The authorisation request and the code exchange must name the same URI, so
  # both are built here.
  defp redirect_uri(provider) when is_map_key(@providers, provider),
    do: UrlBuilder.build_url("/auth/#{provider}/calendar/callback")

  defp url_helper(provider) do
    %{helper: helper, url_helper: key} = Map.fetch!(@providers, provider)
    AppEnv.get_env(:tymeslot, key, helper)
  end
end
