defmodule Tymeslot.Auth.OAuth.ProvidersTest do
  use ExUnit.Case, async: true

  @moduletag :auth

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Auth.OAuth.Providers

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

  describe "logout_url/1" do
    test "is nil until the generic provider's is configured" do
      put_sso_config(site: "https://idp.example.com", logout_url: nil)

      assert Providers.logout_url(:oauth) == nil
    end

    test "resolves a relative path against the provider's base URL" do
      put_sso_config(site: "https://idp.example.com/realms/main/", logout_url: "protocol/logout")

      assert Providers.logout_url(:oauth) == "https://idp.example.com/realms/main/protocol/logout"
    end

    test "never applies to the named providers or a password sign-in" do
      put_sso_config(logout_url: "https://idp.example.com/logout")

      assert Providers.logout_url(:oauth) == "https://idp.example.com/logout"
      assert Enum.map([:google, :github, nil], &Providers.logout_url/1) == [nil, nil, nil]
    end
  end

  describe "configured?/1" do
    @absolute [
      authorize_url: "https://idp.example.com/auth",
      token_url: "https://idp.example.com/token",
      userinfo_url: "https://idp.example.com/userinfo"
    ]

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

  defp put_sso_config(overrides) do
    with_scoped_config(
      :tymeslot,
      :oauth_provider,
      Keyword.merge([client_id: "id", client_secret: "secret", scope: "openid"], overrides)
    )
  end
end
