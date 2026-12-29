defmodule Tymeslot.Auth.OAuth.Providers do
  @moduledoc """
  The social sign-in providers, as data. Everything that differs between
  GitHub, Google and the generic OAuth/OIDC provider (SSO) lives in
  `@providers`; the flow, the HTTP client and the account lookup read it
  rather than branching per provider.

  Per provider:

    * `:slug` - the URL segment (`/auth/github`) and the stored `provider`
    * `:name` - the name shown to users; for the generic provider, the
      fallback when its configuration carries no `:name`
    * `:setting` - the `AppSettings` key that switches it on, read at request
      time because an admin can toggle it without a restart
    * `:uid_field` - the user column holding the provider's stable user ID
    * `:uid_claims` - the userinfo keys that carry that ID, in order of
      preference
    * `:email` - where a verified email comes from: `{:claim, key, absent}`
      when the userinfo response carries `key: true` beside the email, or
      `{:emails_endpoint, url}` for GitHub's list of addresses. `absent` says
      how the claim is read: `:unverified` (only `true` vouches), or
      `:operator_policy` for the generic provider, whose identity provider is
      the operator's own. `OAUTH_EMAIL_VERIFIED_CLAIM` sets that policy:
      `trust_absent` (the default: a missing claim vouches, `false` does not;
      Authentik, Entra ID and some Keycloak setups omit the claim), `require`
      (only `true` vouches) or `ignore` (every email the IdP returns vouches,
      for IdPs that send `false` for addresses they manage themselves).
    * `:auth_scheme` - the `Authorization` scheme for userinfo requests
    * `:authorize_params` - extra authorise-URL parameters; the generic
      provider's `prompt` is added from its configuration (`authorize_params/1`)
    * `:lookup` - the `UserQueries` function (and leading arguments) that
      finds the account by its provider ID; named rather than captured, so
      the table stays free of compile-time dependencies

  Endpoints, scope and client credentials come from `config/1`, since the
  generic provider's are configured at runtime.

  Every provider receives PKCE parameters: GitHub, Google and OIDC servers
  support S256, and RFC 6749 requires a server to ignore request parameters
  it does not recognise, so no per-provider switch is needed.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Integrations.Shared.GoogleConfig

  require Logger

  @type provider :: :github | :google | :oauth

  @type config :: %{
          client_id: String.t() | nil,
          client_secret: String.t() | nil,
          authorize_url: String.t(),
          token_url: String.t(),
          userinfo_url: String.t(),
          scope: String.t()
        }

  @providers %{
    github: %{
      slug: "github",
      name: "GitHub",
      setting: :github_auth_enabled,
      uid_field: :github_user_id,
      uid_claims: ["id"],
      email: {:emails_endpoint, "https://api.github.com/user/emails"},
      auth_scheme: "token",
      authorize_params: %{},
      lookup: {:get_user_by_github_id, []}
    },
    google: %{
      slug: "google",
      name: "Google",
      setting: :google_auth_enabled,
      uid_field: :google_user_id,
      uid_claims: ["id"],
      email: {:claim, "verified_email", :unverified},
      auth_scheme: "Bearer",
      authorize_params: %{prompt: "select_account"},
      lookup: {:get_user_by_google_id, []}
    },
    oauth: %{
      slug: "oauth",
      name: "SSO",
      setting: :oauth_auth_enabled,
      uid_field: :provider_uid,
      uid_claims: ["sub"],
      email: {:claim, "email_verified", :operator_policy},
      auth_scheme: "Bearer",
      authorize_params: %{},
      lookup: {:get_user_by_provider, ["oauth"]}
    }
  }

  # Display order of the sign-in buttons.
  @button_order [:google, :github, :oauth]

  # What the generic provider's configuration must name.
  @endpoints [:authorize_url, :token_url, :userinfo_url]

  @slugs Map.new(@providers, fn {provider, %{slug: slug}} -> {slug, provider} end)

  @doc """
  Resolves a URL segment or stored provider (`"github"`) to its atom.
  """
  @spec parse(term()) :: {:ok, provider()} | {:error, :unsupported_provider}
  def parse(slug) do
    case Map.fetch(@slugs, slug) do
      {:ok, provider} -> {:ok, provider}
      :error -> {:error, :unsupported_provider}
    end
  end

  @doc """
  The static description of `provider` (see the moduledoc).
  """
  @spec fetch!(provider()) :: map()
  def fetch!(provider), do: Map.fetch!(@providers, provider)

  @doc """
  The name shown to users. The generic provider's comes from
  `config :tymeslot, :oauth_provider` when set (on Cloudron, the name of the
  Cloudron identity provider), and is "SSO" otherwise.
  """
  @spec name(provider()) :: String.t()
  def name(:oauth) do
    case String.trim(AppEnv.get_env(:tymeslot, :oauth_provider, [])[:name] || "") do
      "" -> fetch!(:oauth).name
      name -> name
    end
  end

  def name(provider), do: fetch!(provider).name

  @doc "The callback path the provider redirects back to."
  @spec callback_path(provider()) :: String.t()
  def callback_path(provider), do: "/auth/#{fetch!(provider).slug}/callback"

  @doc "Whether the admin has switched sign-in with `provider` on."
  @spec enabled?(provider()) :: boolean()
  def enabled?(provider), do: AppSettings.get(fetch!(provider).setting) == true

  @doc """
  Whether `provider` has what a sign-in needs: its client credentials and,
  for the generic provider, endpoints that resolve to absolute URLs. A blank
  value counts as missing.
  """
  @spec configured?(provider()) :: boolean()
  def configured?(:oauth) do
    config = AppEnv.get_env(:tymeslot, :oauth_provider, [])

    credentials?(config[:client_id], config[:client_secret]) and
      Enum.all?(@endpoints, &resolvable?(config[&1], config[:site]))
  end

  def configured?(provider) do
    %{client_id: id, client_secret: secret} = config(provider)
    credentials?(id, secret)
  end

  defp credentials?(id, secret), do: present?(id) and present?(secret)

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # A relative endpoint needs an absolute base URL to resolve against.
  defp resolvable?(endpoint, site) do
    present?(endpoint) and
      (absolute?(endpoint) or (is_nil(URI.parse(endpoint).scheme) and absolute?(site)))
  end

  defp absolute?(url) when is_binary(url) do
    %URI{scheme: scheme, host: host} = URI.parse(url)
    scheme in ["http", "https"] and present?(host)
  end

  defp absolute?(_missing), do: false

  @doc """
  The enabled providers in button order, as `%{slug: _, name: _}`.
  """
  @spec enabled() :: [%{slug: String.t(), name: String.t()}]
  def enabled do
    for provider <- @button_order, enabled?(provider) do
      %{slug: fetch!(provider).slug, name: name(provider)}
    end
  end

  @doc """
  The enabled providers `user` can sign in with, in button order: those whose
  ID the account carries. The generic provider's ID is only its own when the
  account was created through it.
  """
  @spec linked(map()) :: [provider()]
  def linked(user) when is_map(user) do
    Enum.filter(@button_order, &(enabled?(&1) and linked?(user, &1)))
  end

  defp linked?(%{provider: "oauth", provider_uid: uid}, :oauth), do: present?(uid)
  defp linked?(_user, :oauth), do: false
  defp linked?(user, provider), do: present?(Map.get(user, fetch!(provider).uid_field))

  @doc """
  Finds the account carrying `uid` as its ID at `provider`.
  """
  @spec find_user(provider(), String.t() | nil, module()) :: {:ok, map()} | {:error, :not_found}
  def find_user(_provider, uid, _repo) when not is_binary(uid) or uid == "",
    do: {:error, :not_found}

  def find_user(provider, uid, repo) do
    {function, leading} = fetch!(provider).lookup
    apply(UserQueries, function, leading ++ [uid, repo])
  end

  @doc """
  The extra parameters `provider`'s authorise URL carries. The generic
  provider's `prompt` is the operator's (`OAUTH_PROMPT`): `login`, for one,
  has the provider ask for credentials even when it still has a session.
  """
  @spec authorize_params(provider()) :: %{optional(:prompt) => String.t()}
  def authorize_params(:oauth) do
    case AppEnv.get_env(:tymeslot, :oauth_provider, [])[:prompt] do
      nil -> fetch!(:oauth).authorize_params
      prompt -> Map.put(fetch!(:oauth).authorize_params, :prompt, prompt)
    end
  end

  def authorize_params(provider), do: fetch!(provider).authorize_params

  @doc """
  Where signing out at `provider` starts, or `nil` when signing out ends the
  Tymeslot session only. Only the generic provider can have one
  (`OAUTH_LOGOUT_URL`), and only while it is `configured?/1`: signing out of
  Google or GitHub would sign the visitor out of far more than Tymeslot.
  """
  @spec logout_url(provider() | nil) :: String.t() | nil
  def logout_url(:oauth) do
    config = AppEnv.get_env(:tymeslot, :oauth_provider, [])

    if configured?(:oauth) and resolvable?(config[:logout_url], config[:site]) and
         not missing_scheme?(config[:logout_url], config[:site]),
       do: absolute_url(config[:logout_url], config[:site])
  end

  def logout_url(_provider), do: nil

  # `idp.example.com/logout` parses as a relative path, and would resolve to
  # `https://idp.example.com/idp.example.com/logout`.
  defp missing_scheme?(url, site) when is_binary(site) do
    [first_segment | _rest] = String.split(url, "/")
    String.downcase(first_segment) == String.downcase(URI.parse(site).host || "")
  end

  defp missing_scheme?(_url, _no_site), do: false

  @url_vars [
    authorize_url: "OAUTH_AUTHORIZE_URL",
    token_url: "OAUTH_TOKEN_URL",
    userinfo_url: "OAUTH_USERINFO_URL",
    logout_url: "OAUTH_LOGOUT_URL"
  ]

  @doc """
  Logs a warning naming the variables that make the browser or Tymeslot reach
  the generic provider over plain HTTP. Run at boot. It never refuses them: only
  the operator knows whether the network in between is safe, as it is between
  containers on one machine or inside a VPN. Loopback addresses are left out.
  """
  @spec warn_if_plain_http() :: :ok
  def warn_if_plain_http do
    vars = if configured?(:oauth), do: plain_http_vars(), else: []

    if vars != [] do
      Logger.warning(
        "SSO is set up over plain HTTP (#{Enum.join(vars, ", ")}), so what is sent to " <>
          "those addresses, secrets and tokens included, is unencrypted. Anyone who can " <>
          "read or change that traffic may be able to take over accounts. Use HTTPS " <>
          "unless the network between Tymeslot, your users and the identity provider is " <>
          "private to you.",
        env_vars: vars
      )
    end

    :ok
  end

  @doc """
  Logs a warning when `OAUTH_LOGOUT_URL` is set but cannot be used, so that
  signing out ends the Tymeslot session only: a full address without its
  `https://`, or a relative path without an absolute base URL. Run at boot.

  Without its `https://`, an address on another host than the base URL's cannot
  be told from a path, so it is only noticed when it has a port.
  """
  @spec warn_if_logout_url_unusable() :: :ok
  def warn_if_logout_url_unusable do
    config = AppEnv.get_env(:tymeslot, :oauth_provider, [])

    if configured?(:oauth) and present?(config[:logout_url]) and logout_url(:oauth) == nil do
      Logger.warning(
        "OAUTH_LOGOUT_URL is ignored, so signing out leaves SSO users signed in at the " <>
          "identity provider. Set it to a full address starting with https://, or to a " <>
          "path together with an OAUTH_PROVIDER_URL that starts with https://.",
        env_vars: ["OAUTH_LOGOUT_URL"]
      )
    end

    :ok
  end

  # A relative endpoint takes its scheme from the base URL, so that is the
  # variable to change.
  defp plain_http_vars do
    config = AppEnv.get_env(:tymeslot, :oauth_provider, [])

    for {key, var} <- @url_vars,
        url = config[key],
        resolvable?(url, config[:site]),
        plain_http?(absolute_url(url, config[:site])),
        uniq: true do
      if URI.parse(url).scheme, do: var, else: "OAUTH_PROVIDER_URL"
    end
  end

  defp plain_http?(url) do
    %URI{scheme: scheme, host: host} = URI.parse(url)
    scheme == "http" and String.downcase(host || "") not in ["localhost", "127.0.0.1", "::1"]
  end

  @doc """
  Endpoints, scope and client credentials for `provider`. The generic
  provider's come from `config :tymeslot, :oauth_provider`, and raise when a
  required one is missing; an endpoint given as a relative path is resolved
  against the provider's base URL (`:site`).
  """
  @spec config(provider()) :: config()
  def config(:github) do
    %{
      client_id: AppEnv.get_system_env("GITHUB_CLIENT_ID"),
      client_secret: AppEnv.get_system_env("GITHUB_CLIENT_SECRET"),
      authorize_url: "https://github.com/login/oauth/authorize",
      token_url: "https://github.com/login/oauth/access_token",
      userinfo_url: "https://api.github.com/user",
      scope: "user:email"
    }
  end

  def config(:google) do
    %{
      client_id: AppEnv.get_system_env("GOOGLE_CLIENT_ID"),
      client_secret: AppEnv.get_system_env("GOOGLE_CLIENT_SECRET"),
      authorize_url: GoogleConfig.authorize_url(),
      token_url: GoogleConfig.token_url(),
      userinfo_url: GoogleConfig.userinfo_url(),
      scope: "email profile"
    }
  end

  def config(:oauth) do
    config = AppEnv.get_env(:tymeslot, :oauth_provider, [])

    case Enum.filter([:client_id, :client_secret | @endpoints], &is_nil(config[&1])) do
      [] ->
        config
        |> Keyword.take([:client_id, :client_secret])
        |> Map.new()
        |> Map.merge(Map.new(@endpoints, &{&1, absolute_url(config[&1], config[:site])}))
        |> Map.put(:scope, Keyword.get(config, :scope, "openid email profile"))

      missing ->
        raise "Generic OAuth config incomplete, missing keys: #{inspect(missing)}. " <>
                "Set the corresponding OAUTH_* environment variables."
    end
  end

  # An endpoint may be configured as a path relative to the provider's base
  # URL (`OAUTH_PROVIDER_URL`).
  defp absolute_url(url, site) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: nil} when is_binary(site) -> site |> URI.merge(url) |> URI.to_string()
      _absolute_or_no_site -> url
    end
  end
end
