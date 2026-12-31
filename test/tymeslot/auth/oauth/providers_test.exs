defmodule Tymeslot.Auth.OAuth.ProvidersTest do
  use ExUnit.Case, async: true

  @moduletag :auth

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Test.LogCapture

  describe "config(:oauth)" do
    test "resolves relative endpoints against the provider's base URL" do
      put_sso_config(
        site: "https://idp.example.com/realms/main/",
        authorize_url: "protocol/auth",
        token_url: "https://other.example.com/token",
        userinfo_url: "/userinfo"
      )

      config = Providers.config(:oauth)

      assert config.authorize_url == "https://idp.example.com/realms/main/protocol/auth"
      assert config.token_url == "https://other.example.com/token"
      assert config.userinfo_url == "https://idp.example.com/userinfo"
    end

    test "needs no base URL when every endpoint is absolute" do
      put_sso_config(
        site: nil,
        authorize_url: "https://idp.example.com/auth",
        token_url: "https://idp.example.com/token",
        userinfo_url: "https://idp.example.com/userinfo"
      )

      assert Providers.config(:oauth).token_url == "https://idp.example.com/token"
    end

    test "raises naming a missing endpoint" do
      put_sso_config(
        authorize_url: "https://idp.example.com/auth",
        token_url: nil,
        userinfo_url: "/u"
      )

      assert_raise RuntimeError, ~r/:token_url/, fn -> Providers.config(:oauth) end
    end
  end

  @absolute [
    authorize_url: "https://idp.example.com/auth",
    token_url: "https://idp.example.com/token",
    userinfo_url: "https://idp.example.com/userinfo"
  ]

  describe "logout_url/1" do
    test "is nil until the generic provider's is configured" do
      put_sso_config([site: "https://idp.example.com", logout_url: nil] ++ @absolute)

      assert Providers.logout_url(:oauth) == nil
    end

    test "is nil while a sign-in with the generic provider is not fully configured" do
      logout = [logout_url: "https://idp.example.com/logout"] ++ @absolute

      for key <- [:client_id, :client_secret | Keyword.keys(@absolute)] do
        put_sso_config(Keyword.put(logout, key, nil))
        assert {key, Providers.logout_url(:oauth)} == {key, nil}
      end
    end

    test "resolves a relative path against the provider's base URL" do
      put_sso_config(
        [site: "https://idp.example.com/realms/main/", logout_url: "protocol/logout"] ++ @absolute
      )

      assert Providers.logout_url(:oauth) == "https://idp.example.com/realms/main/protocol/logout"
    end

    test "is nil for the provider's own address without its https://" do
      for logout_url <- ["idp.example.com/logout", "IdP.example.com/logout", "idp.example.com"] do
        put_sso_config(
          [site: "https://idp.example.com/realms", logout_url: logout_url] ++ @absolute
        )

        assert {logout_url, Providers.logout_url(:oauth)} == {logout_url, nil}
      end
    end

    test "takes a relative path with a dot in it for a path" do
      put_sso_config(
        [site: "https://idp.example.com", logout_url: "index.php/logout"] ++ @absolute
      )

      assert Providers.logout_url(:oauth) == "https://idp.example.com/index.php/logout"
    end

    test "never applies to the named providers or a password sign-in" do
      put_sso_config([logout_url: "https://idp.example.com/logout"] ++ @absolute)

      assert Providers.logout_url(:oauth) == "https://idp.example.com/logout"
      assert Enum.map([:google, :github, nil], &Providers.logout_url/1) == [nil, nil, nil]
    end
  end

  describe "configured?/1" do
    test "holds for credentials with absolute endpoints, with or without a base URL" do
      put_sso_config(@absolute)
      assert Providers.configured?(:oauth)

      put_sso_config([site: "https://idp.example.com"] ++ @absolute)
      assert Providers.configured?(:oauth)
    end

    test "fails when any required value is missing or blank" do
      for key <- [:client_id, :client_secret | Keyword.keys(@absolute)],
          value <- [nil, "", "  "] do
        put_sso_config(Keyword.put(@absolute, key, value))

        refute Providers.configured?(:oauth), "expected #{key}: #{inspect(value)} to be refused"
      end
    end

    test "needs an absolute base URL for a relative endpoint" do
      relative = Keyword.put(@absolute, :token_url, "/token")

      put_sso_config([site: "https://idp.example.com"] ++ relative)
      assert Providers.configured?(:oauth)

      for site <- [nil, "", "idp.example.com"] do
        put_sso_config([site: site] ++ relative)
        refute Providers.configured?(:oauth), "expected site: #{inspect(site)} to be refused"
      end
    end

    test "needs both client credentials for a named provider" do
      with_scoped_system_env(%{"GOOGLE_CLIENT_ID" => "id", "GOOGLE_CLIENT_SECRET" => "secret"})
      assert Providers.configured?(:google)

      with_scoped_system_env(%{"GOOGLE_CLIENT_SECRET" => " "})
      refute Providers.configured?(:google)

      with_scoped_system_env(%{"GITHUB_CLIENT_ID" => nil, "GITHUB_CLIENT_SECRET" => "secret"})
      refute Providers.configured?(:github)
    end
  end

  describe "warn_if_plain_http/0" do
    test "names the variables behind plain HTTP addresses" do
      put_sso_config(
        authorize_url: "https://idp.example.com/auth",
        token_url: "http://idp.internal:9000/token",
        userinfo_url: "HTTP://192.168.1.10/userinfo",
        logout_url: "http://idp.internal:9000/logout"
      )

      assert plain_http_warnings() == [
               ["OAUTH_TOKEN_URL", "OAUTH_USERINFO_URL", "OAUTH_LOGOUT_URL"]
             ]
    end

    test "names the base URL once for the relative endpoints that inherit it" do
      put_sso_config(
        site: "http://idp.internal:9000",
        authorize_url: "https://idp.example.com/auth",
        token_url: "/token",
        userinfo_url: "/userinfo"
      )

      assert plain_http_warnings() == [["OAUTH_PROVIDER_URL"]]
    end

    test "stays silent over HTTPS, even with an unused plain HTTP base URL" do
      put_sso_config([site: "http://idp.example.com"] ++ @absolute)

      assert plain_http_warnings() == []
    end

    test "stays silent for loopback addresses, but not for hosts that resemble them" do
      for host <- ~w(localhost LOCALHOST 127.0.0.1 [::1]) do
        put_sso_config(Keyword.put(@absolute, :token_url, "http://#{host}:9000/token"))
        assert {host, plain_http_warnings()} == {host, []}
      end

      for host <- ~w(localhost.example.com localhost@idp.example.com) do
        put_sso_config(Keyword.put(@absolute, :token_url, "http://#{host}/token"))
        assert {host, plain_http_warnings()} == {host, [["OAUTH_TOKEN_URL"]]}
      end
    end

    test "stays silent while the provider is not fully configured" do
      put_sso_config(client_secret: nil, token_url: "http://idp.example.com/token")

      assert plain_http_warnings() == []
    end

    test "leaves out a relative logout path that no base URL can complete" do
      for site <- [nil, "", "idp.example.com"] do
        put_sso_config([site: site, logout_url: "/logout"] ++ @absolute)
        assert {site, plain_http_warnings()} == {site, []}
      end
    end
  end

  describe "warn_if_logout_url_unusable/0" do
    test "says so when the logout URL is set but cannot be used" do
      for {site, logout_url} <- [
            {"https://idp.example.com", "idp.example.com:8080/logout"},
            {"https://idp.example.com/", "idp.example.com/logout"},
            {nil, "/logout"},
            {"", "/logout"},
            {"idp.example.com", "/logout"}
          ] do
        put_sso_config([site: site, logout_url: logout_url] ++ @absolute)
        assert {site, logout_url_warnings()} == {site, [["OAUTH_LOGOUT_URL"]]}
      end
    end

    test "stays silent when it is usable, unset, or the provider is not configured" do
      for config <- [
            [logout_url: "https://idp.example.com/logout"] ++ @absolute,
            [site: "https://idp.example.com", logout_url: "/logout"] ++ @absolute,
            [logout_url: nil] ++ @absolute,
            [logout_url: "/logout", token_url: nil]
          ] do
        put_sso_config(config)
        assert {config, logout_url_warnings()} == {config, []}
      end
    end
  end

  describe "name/1" do
    test "names the generic provider after its configured name" do
      put_sso_config(name: "  Beaver Cloud ")

      assert Providers.name(:oauth) == "Beaver Cloud"
    end

    test "falls back to SSO when no name is configured" do
      put_sso_config(name: nil)
      assert Providers.name(:oauth) == "SSO"

      put_sso_config(name: "   ")
      assert Providers.name(:oauth) == "SSO"
    end

    test "leaves the named providers alone" do
      put_sso_config(name: "Beaver Cloud")

      assert Providers.name(:github) == "GitHub"
    end
  end

  # The variables each logged warning names.
  defp plain_http_warnings, do: warned_vars(&Providers.warn_if_plain_http/0)
  defp logout_url_warnings, do: warned_vars(&Providers.warn_if_logout_url_unusable/0)

  defp warned_vars(check) do
    LogCapture.with_capture([scope: :test, level: :warning], fn ->
      assert check.() == :ok
    end)

    for %{meta: %{env_vars: vars}} <- LogCapture.drain(), do: vars
  end

  defp put_sso_config(overrides) do
    with_scoped_config(
      :tymeslot,
      :oauth_provider,
      Keyword.merge([client_id: "id", client_secret: "secret", scope: "openid"], overrides)
    )
  end
end
