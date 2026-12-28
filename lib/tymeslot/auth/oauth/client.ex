defmodule Tymeslot.Auth.OAuth.Client do
  @moduledoc """
  The HTTP side of social sign-in: the authorise and logout URLs, the code
  exchange, and authenticated requests to the provider's API. What differs per provider
  comes from `Tymeslot.Auth.OAuth.Providers`.

  Requests go through `Tymeslot.Infrastructure.HTTPClient` directly rather
  than the swappable `:http_client_module`: the provider is the boundary, and
  tests stub it with `Req.Test`, which that client already routes to.
  """

  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Infrastructure.HTTPClient

  require Logger

  @user_agent "Tymeslot-Scheduler"

  @type provider :: Providers.provider()
  @typedoc """
  What a code is exchanged for. `id_token` is `nil` from a provider that is not
  OIDC, or when the scope leaves out `openid`. Its signature is not checked, so
  nothing may be decided from its contents; it is only handed back to the
  provider when signing out.
  """
  @type tokens :: %{access_token: String.t(), id_token: String.t() | nil}
  @type error :: {:provider_rejected, term()} | {:transport, term()} | {:invalid_response, term()}

  @doc """
  The URL that starts the flow at the provider, carrying the state and the
  PKCE code challenge.
  """
  @spec authorize_url(provider(), String.t(), %{state: String.t(), code_challenge: String.t()}) ::
          String.t()
  def authorize_url(provider, redirect_uri, %{state: state, code_challenge: challenge}) do
    config = Providers.config(provider)

    query =
      Map.merge(Providers.authorize_params(provider), %{
        response_type: "code",
        client_id: config.client_id,
        redirect_uri: redirect_uri,
        scope: config.scope,
        state: state,
        code_challenge: challenge,
        code_challenge_method: "S256"
      })

    config.authorize_url <> "?" <> URI.encode_query(query)
  end

  @doc """
  The URL that signs the visitor out at the provider, or `nil` when the
  provider has none configured. With the session's `id_token` it carries the
  RP-Initiated Logout parameters, `return_url` among them; without one it is
  the configured URL as it stands (see `Tymeslot.Auth.OAuth.ProviderLogout`).
  """
  @spec logout_url(provider() | nil, String.t() | nil, String.t()) :: String.t() | nil
  def logout_url(provider, id_token, return_url) do
    case {Providers.logout_url(provider), id_token} do
      {nil, _id_token} ->
        nil

      {url, nil} ->
        url

      {url, id_token} ->
        query =
          URI.encode_query(%{
            id_token_hint: id_token,
            client_id: Providers.config(provider).client_id,
            post_logout_redirect_uri: return_url
          })

        url |> URI.parse() |> URI.append_query(query) |> URI.to_string()
    end
  end

  @doc """
  Exchanges the authorisation code for the provider's tokens, proving
  possession of the PKCE code verifier.

  The client authenticates with HTTP Basic and also names itself in the
  body, which every provider here accepts.
  """
  @spec exchange_code(provider(), String.t(), String.t(), String.t()) ::
          {:ok, tokens()} | {:error, error()}
  def exchange_code(provider, code, code_verifier, redirect_uri) do
    config = Providers.config(provider)

    body =
      URI.encode_query(%{
        grant_type: "authorization_code",
        code: code,
        redirect_uri: redirect_uri,
        client_id: config.client_id,
        code_verifier: code_verifier
      })

    headers = [
      {"Authorization", "Basic " <> Base.encode64("#{config.client_id}:#{config.client_secret}")},
      {"Content-Type", "application/x-www-form-urlencoded"}
    ]

    case request(:post, config.token_url, body, headers) do
      {:ok, %{"access_token" => token} = response} when is_binary(token) and token != "" ->
        {:ok, %{access_token: token, id_token: id_token(response)}}

      # GitHub answers a bad or reused code with 200 and an `error` field.
      {:ok, %{} = response} ->
        {:error, {:provider_rejected, Map.get(response, "error", :no_access_token)}}

      {:ok, _not_an_object} ->
        {:error, {:invalid_response, :not_an_object}}

      {:error, _reason} = error ->
        error
    end
  end

  defp id_token(%{"id_token" => token}) when is_binary(token) and token != "", do: token
  defp id_token(_response), do: nil

  @doc """
  The signed-in user's profile from the provider's userinfo endpoint.
  """
  @spec fetch_userinfo(provider(), String.t()) :: {:ok, map()} | {:error, error()}
  def fetch_userinfo(provider, token) do
    case get(provider, Providers.config(provider).userinfo_url, token) do
      {:ok, %{} = user_info} -> {:ok, user_info}
      {:ok, _not_an_object} -> {:error, {:invalid_response, :not_an_object}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  An authenticated GET against the provider's API, decoded from JSON.
  """
  @spec get(provider(), String.t(), String.t()) :: {:ok, term()} | {:error, error()}
  def get(provider, url, token) do
    authorization = "#{Providers.fetch!(provider).auth_scheme} #{token}"
    request(:get, url, "", [{"Authorization", authorization}])
  end

  defp request(method, url, body, headers) do
    headers = [{"User-Agent", @user_agent}, {"Accept", "application/json"} | headers]

    case HTTPClient.request(method, url, body, headers) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        decode(body)

      {:ok, %{status: status}} ->
        Logger.warning("OAuth provider refused a request",
          origin: HTTPClient.log_safe_origin(url),
          status: status
        )

        {:error, {:provider_rejected, status}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _decode_error} -> {:error, {:invalid_response, :not_json}}
    end
  end
end
