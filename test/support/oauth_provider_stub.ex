defmodule Tymeslot.Test.OAuthProviderStub do
  @moduledoc """
  Scripts an OAuth provider's HTTP endpoints through `Req.Test`.

  `stub_provider/1` takes the JSON body each request path should answer with.
  Every request is also reported to the calling test as
  `{:provider_request, method, path, params, authorization}`, with the form
  body or query string decoded into `params` and the `Authorization` header
  (or nil), so a test can assert what was sent (the PKCE verifier on the
  token exchange, for instance) rather than only what came back.

  `sign_in/3` drives the whole browser side of a login: it starts the flow at
  `/auth/:provider`, reads the state from the authorise redirect, and returns
  the conn from the provider's callback, with any extra callback parameters
  merged in.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest
  import Plug.Conn
  import Tymeslot.ConfigTestHelpers

  alias Req.Test, as: ReqTest
  alias Tymeslot.AppEnv

  @endpoint TymeslotWeb.Endpoint

  @github %{
    "/login/oauth/access_token" => %{"access_token" => "github-token", "token_type" => "bearer"}
  }

  @google %{
    "/token" => %{"access_token" => "google-token", "token_type" => "Bearer"}
  }

  @sso_config [
    client_id: "sso-client",
    client_secret: "sso-secret",
    site: "https://sso.example.com",
    authorize_url: "https://sso.example.com/authorize",
    token_url: "https://sso.example.com/token",
    userinfo_url: "https://sso.example.com/userinfo",
    scope: "openid email profile"
  ]

  @credential_vars ~w(GITHUB_CLIENT_ID GITHUB_CLIENT_SECRET GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET)

  @doc """
  ExUnit `setup` callback: switches GitHub, Google and SSO sign-in on and
  gives each client credentials (SSO pointing at `sso.example.com`), for the
  calling test alone. A test changing `:social_auth` or `:oauth_provider`
  afterwards uses `with_scoped_config/3` too: a node-wide change would stay
  hidden behind this one.
  """
  @spec setup_providers(map()) :: :ok
  def setup_providers(_context) do
    with_scoped_config(:tymeslot, provider_settings())
    with_scoped_system_env(credentials())
  end

  @doc """
  As `setup_providers/1`, for the whole node: a browser test's pages are
  served by processes a scoped override does not reach. Requires
  `async: false`.
  """
  @spec setup_providers_node_wide(map()) :: :ok
  def setup_providers_node_wide(_context) do
    setup_config(:tymeslot, provider_settings())

    originals = Map.new(@credential_vars, &{&1, System.get_env(&1)})
    System.put_env(credentials())
    on_exit(fn -> System.put_env(originals) end)
  end

  defp provider_settings do
    social_auth = AppEnv.get_env(:tymeslot, :social_auth, [])

    [
      social_auth:
        Keyword.merge(social_auth,
          github_enabled: true,
          google_enabled: true,
          oauth_enabled: true
        ),
      oauth_provider: @sso_config
    ]
  end

  defp credentials, do: Map.new(@credential_vars, &{&1, "test-" <> String.downcase(&1)})

  @doc """
  Answers the SSO provider's token and userinfo endpoints. `tokens` is merged
  into the token response (an `"id_token"`, for instance).
  """
  @spec stub_sso(map(), map()) :: :ok
  def stub_sso(userinfo, tokens \\ %{}) do
    stub_provider(%{
      "/token" => Map.merge(%{"access_token" => "sso-token", "token_type" => "Bearer"}, tokens),
      "/userinfo" => userinfo
    })
  end

  @doc """
  Answers GitHub's token, `/user` and `/user/emails` endpoints.
  """
  @spec stub_github(map(), list(map())) :: :ok
  def stub_github(user, emails \\ []) do
    @github
    |> Map.merge(%{"/user" => user, "/user/emails" => emails})
    |> stub_provider()
  end

  @doc """
  Answers Google's token and v1 userinfo endpoints.
  """
  @spec stub_google(map()) :: :ok
  def stub_google(userinfo) do
    @google
    |> Map.put("/oauth2/v1/userinfo", userinfo)
    |> stub_provider()
  end

  @doc """
  Answers each request path with its JSON body, or hands the conn to a
  one-argument function for anything else (an error status, a transport
  failure), with the request's body, already read, in `conn.assigns.raw_body`;
  any other path gets a 404.
  """
  @spec stub_provider(%{String.t() => term() | (Plug.Conn.t() -> Plug.Conn.t())}) :: :ok
  def stub_provider(responses) do
    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = read_body(conn)
      params = Map.merge(URI.decode_query(conn.query_string), URI.decode_query(body))
      authorization = conn |> get_req_header("authorization") |> List.first()
      send(test_pid, {:provider_request, conn.method, conn.request_path, params, authorization})

      case Map.fetch(responses, conn.request_path) do
        {:ok, respond} when is_function(respond, 1) -> respond.(assign(conn, :raw_body, body))
        {:ok, response} -> ReqTest.json(conn, response)
        :error -> send_resp(conn, 404, "not found")
      end
    end)
  end

  @doc """
  Starts a sign-in at `/auth/:provider` and follows it back through the
  callback, returning the callback's conn. The state and PKCE values are the
  ones the server itself issued.
  """
  @spec sign_in(Plug.Conn.t(), String.t(), map()) :: Plug.Conn.t()
  def sign_in(conn, provider, callback_params \\ %{}) do
    start = get(conn, "/auth/#{provider}")
    %{"state" => state} = start |> redirected_to(302) |> authorise_params()

    start
    |> recycle()
    |> get(
      "/auth/#{provider}/callback",
      Map.merge(%{"code" => "provider-code", "state" => state}, callback_params)
    )
  end

  @doc """
  Decodes the query string of a provider authorise URL.
  """
  @spec authorise_params(String.t()) :: map()
  def authorise_params(url), do: url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
end
