defmodule TymeslotWeb.ProviderLogoutJourneyTest do
  @moduledoc """
  Signing out of an SSO session, driven through the router from the sign-in at
  the provider to the page the visitor lands on afterwards. Only the
  provider's HTTP endpoints are stubbed (`Tymeslot.Test.OAuthProviderStub`).
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :auth
  @moduletag :controllers
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory, only: [insert: 1, insert: 2]
  import Tymeslot.Test.OAuthProviderStub

  alias Phoenix.Flash
  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.Session
  alias Tymeslot.Auth.UserSessionSchema
  alias Tymeslot.Auth.Verification
  alias Tymeslot.AuthTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.Security.Password
  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.Plugs.SignupBrowser

  @logout_url "https://sso.example.com/logout"
  @id_token "header.payload.signature"

  setup :setup_providers

  setup do
    with_scoped_config(:tymeslot, :enforce_legal_agreements, false)
    configure_sso(logout_url: @logout_url)
    {:ok, user: insert(:user, provider: "oauth", provider_uid: "sub-1")}
  end

  describe "signing out of an SSO session" do
    test "ends it here, then continues at the provider with the session's ID token" do
      signed_in = sso_sign_in(%{"id_token" => @id_token})
      token = get_session(signed_in, :user_token)

      conn = sign_out(signed_in)

      {url, params} = provider_logout(conn)
      assert url == @logout_url

      assert params == %{
               "id_token_hint" => @id_token,
               "client_id" => "sso-client",
               "post_logout_redirect_uri" => Endpoint.url() <> "/auth/signed-out"
             }

      refute get_session(conn, :user_token)
      assert Session.get_user_by_token(token) == nil
      assert Repo.all(UserSessionSchema) == []
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    test "never redirects, which the CSP form-action would block" do
      conn = %{"id_token" => @id_token} |> sso_sign_in() |> sign_out()

      assert conn.status == 200
      assert get_resp_header(conn, "location") == []
      [csp] = get_resp_header(conn, "content-security-policy")
      refute csp =~ "sso.example.com"
    end

    test "uses the logout URL as written when the provider issued no ID token" do
      conn = %{} |> sso_sign_in() |> sign_out()

      assert provider_logout(conn) == {@logout_url, %{}}
    end

    test "uses the logout URL as written when the ID token is too long to put in it" do
      conn = %{"id_token" => String.duplicate("a", 6_001)} |> sso_sign_in() |> sign_out()

      assert provider_logout(conn) == {@logout_url, %{}}
    end

    test "keeps the logout URL's own parameters" do
      configure_sso(logout_url: @logout_url <> "?realm=staff")

      {url, params} =
        %{"id_token" => @id_token} |> sso_sign_in() |> sign_out() |> provider_logout()

      assert url == @logout_url
      assert %{"realm" => "staff", "id_token_hint" => @id_token} = params
    end

    test "after a first sign-up, uses the logout URL as written" do
      stub_sso(%{"sub" => "new-sub", "email" => "new@example.com"}, %{"id_token" => @id_token})

      signed_up =
        build_conn()
        |> sign_in("oauth")
        |> recycle()
        |> post(~p"/auth/complete", %{"auth" => %{}, "profile" => %{"full_name" => "New User"}})

      assert get_session(signed_up, :user_token)
      assert signed_up |> sign_out() |> provider_logout() == {@logout_url, %{}}
    end

    test "after verifying the account's email from its link, uses the logout URL as written" do
      user = insert(:user, provider: "oauth", provider_uid: "sub-2", verified_at: nil)
      browser = get(build_conn(), ~p"/auth/signup")

      {:ok, _user, token} =
        Verification.issue_verification_token(user.id, SignupBrowser.id(browser))

      signed_in = browser |> recycle() |> post(~p"/auth/verify-complete/#{token}")

      assert get_session(signed_in, :user_token)
      assert signed_in |> sign_out() |> provider_logout() == {@logout_url, %{}}
    end

    test "still ends the provider's when the session here has expired" do
      signed_in = sso_sign_in(%{"id_token" => @id_token})
      yesterday = DateTime.add(DateTime.utc_now(:second), -1, :day)
      Repo.update_all(UserSessionSchema, set: [expires_at: yesterday])

      conn = sign_out(signed_in)

      assert {@logout_url, %{"id_token_hint" => @id_token}} = provider_logout(conn)
      refute get_session(conn, :user_token)
      assert Repo.all(UserSessionSchema) == []
    end

    test "still ends the provider's once the expired session has been cleaned up" do
      signed_in = sso_sign_in(%{"id_token" => @id_token})
      Repo.delete_all(UserSessionSchema)

      assert signed_in |> sign_out() |> provider_logout() == {@logout_url, %{}}
    end

    test "still ends the provider's after another page dropped the expired session" do
      signed_in = sso_sign_in(%{"id_token" => @id_token})
      yesterday = DateTime.add(DateTime.utc_now(:second), -1, :day)
      Repo.update_all(UserSessionSchema, set: [expires_at: yesterday])

      login = signed_in |> recycle() |> get(~p"/auth/login")
      refute get_session(login, :user_token)

      signed_out = sign_out(login)
      assert provider_logout(signed_out) == {@logout_url, %{}}

      # Signed out of both by now: there is nothing left to end.
      assert signed_out |> sign_out() |> redirected_to() == "/auth/login?signed_out=1"
    end
  end

  describe "signing out ends the Tymeslot session only" do
    test "when no logout URL is configured, and no ID token is kept" do
      configure_sso(logout_url: nil)
      signed_in = sso_sign_in(%{"id_token" => @id_token})

      assert %{sign_in_provider: :oauth, oauth_id_token: nil} = Repo.one!(UserSessionSchema)
      assert signed_in |> sign_out() |> redirected_to() == "/auth/login?signed_out=1"
    end

    test "when the provider's settings have been removed since" do
      signed_in = sso_sign_in(%{"id_token" => @id_token})
      configure_sso(client_secret: nil)

      conn = sign_out(signed_in)

      assert redirected_to(conn) == "/auth/login?signed_out=1"
      assert Repo.all(UserSessionSchema) == []
    end

    test "for a password session started after an SSO one" do
      user =
        insert(:user,
          password_hash: Password.hash_password("Password123!"),
          verified_at: DateTime.utc_now(:second)
        )

      sso = sso_sign_in(%{"id_token" => @id_token})
      Repo.delete_all(UserSessionSchema)

      signed_in =
        sso
        |> recycle()
        |> post(~p"/auth/session", %{"email" => user.email, "password" => "Password123!"})

      assert get_session(signed_in, :user_token)
      Repo.delete_all(UserSessionSchema)
      assert signed_in |> sign_out() |> redirected_to() == "/auth/login?signed_out=1"
    end

    test "for a GitHub session" do
      insert(:user, provider: "github", github_user_id: "9001")
      stub_github(%{"id" => 9001})

      signed_in = sign_in(build_conn(), "github")

      assert get_session(signed_in, :user_token)
      assert signed_in |> sign_out() |> redirected_to() == "/auth/login?signed_out=1"
    end

    test "for a session started without a provider", %{conn: conn} do
      conn = conn |> AuthTestHelpers.log_in_user(insert(:user)) |> delete(~p"/auth/logout")

      assert redirected_to(conn) == "/auth/login?signed_out=1"
    end

    test "for a browser with no session at all", %{conn: conn} do
      assert conn |> delete(~p"/auth/logout") |> redirected_to() == "/auth/login?signed_out=1"
    end
  end

  test "the ID token is encrypted at rest" do
    sso_sign_in(%{"id_token" => @id_token})

    assert Repo.one!(UserSessionSchema).oauth_id_token == @id_token

    %{rows: [[stored]]} = Repo.query!("SELECT oauth_id_token_encrypted FROM user_sessions")
    assert byte_size(stored) > 0
    refute stored =~ @id_token
  end

  describe "GET /auth/signed-out" do
    test "lands on the signed-out login page, even where SSO starts by itself" do
      social_auth = AppEnv.get_env(:tymeslot, :social_auth)
      with_scoped_config(:tymeslot, :password_auth_enabled, false)

      with_scoped_config(
        :tymeslot,
        :social_auth,
        Keyword.merge(social_auth, github_enabled: false, google_enabled: false)
      )

      conn = get(build_conn(), ~p"/auth/signed-out", %{"state" => "ignored"})
      assert redirected_to(conn) == "/auth/login?signed_out=1"

      assert conn |> recycle() |> get(redirected_to(conn)) |> html_response(200) =~
               "Logged out successfully."
    end

    test "does not tell someone still signed in that they are signed out", %{conn: conn} do
      conn = conn |> AuthTestHelpers.log_in_user(insert(:user)) |> get(~p"/auth/signed-out")

      assert redirected_to(conn) == "/dashboard"
      refute Flash.get(conn.assigns.flash, :info) =~ "Logged out"
    end
  end

  defp configure_sso(settings) do
    sso = AppEnv.get_env(:tymeslot, :oauth_provider)
    with_scoped_config(:tymeslot, :oauth_provider, Keyword.merge(sso, settings))
  end

  defp sso_sign_in(tokens) do
    stub_sso(%{"sub" => "sub-1", "email" => "sso@example.com"}, tokens)
    conn = sign_in(build_conn(), "oauth")
    assert get_session(conn, :user_token)
    conn
  end

  defp sign_out(conn), do: conn |> recycle() |> delete(~p"/auth/logout")

  # Where the page sends the browser, by its refresh and by its link alike: the
  # address without its query, and the query decoded.
  defp provider_logout(conn) do
    page = conn |> html_response(200) |> LazyHTML.from_document()

    assert ["0;url=" <> url] =
             page
             |> LazyHTML.query(~s|meta[http-equiv="refresh"]|)
             |> LazyHTML.attribute("content")

    assert page
           |> LazyHTML.query(~s|[data-testid="continue-link"]|)
           |> LazyHTML.attribute("href") == [url]

    uri = URI.parse(url)
    {URI.to_string(%{uri | query: nil}), URI.decode_query(uri.query || "")}
  end
end
