defmodule Tymeslot.Config.RuntimeOAuthConfigTest do
  @moduledoc """
  Pins how `config/runtime.exs` reads the optional variables of the generic
  OAuth/OIDC provider, by evaluating the file under a controlled environment.

  The process environment is replaced wholesale for each read and restored
  straight afterwards, which is why the module is `async: false`.
  """

  use ExUnit.Case, async: false

  @moduletag :auth
  @moduletag sync: :system_env

  import ExUnit.CaptureLog

  alias Config.Reader

  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  # A complete provider. The optional variables are blank rather than absent, so
  # a dotenv file, which fills only unset keys, cannot decide the outcome.
  @sso_env %{
    "ENABLE_OAUTH_AUTH" => "true",
    "OAUTH_CLIENT_ID" => "client",
    "OAUTH_CLIENT_SECRET" => "secret",
    "OAUTH_PROVIDER_URL" => "",
    "OAUTH_AUTHORIZE_URL" => "https://idp.example.com/authorize",
    "OAUTH_TOKEN_URL" => "https://idp.example.com/token",
    "OAUTH_USERINFO_URL" => "https://idp.example.com/userinfo",
    "OAUTH_LOGOUT_URL" => "",
    "OAUTH_PROMPT" => ""
  }

  setup do
    original = System.get_env()
    on_exit(fn -> replace_env(original) end)
  end

  test "blank optional variables count as unset" do
    config = sso_config(%{})

    assert config[:client_id] == "client"
    assert Keyword.fetch!(config, :logout_url) == nil
    assert Keyword.fetch!(config, :prompt) == nil
  end

  describe "OAUTH_LOGOUT_URL" do
    test "is read" do
      config = sso_config(%{"OAUTH_LOGOUT_URL" => "https://idp.example.com/logout"})

      assert config[:logout_url] == "https://idp.example.com/logout"
    end

    test "stops the boot over plain HTTP, since it carries an ID token" do
      assert_raise RuntimeError, ~r/must use HTTPS.*OAUTH_LOGOUT_URL/s, fn ->
        sso_config(%{"OAUTH_LOGOUT_URL" => "http://idp.example.com/logout"})
      end
    end

    test "as a relative path needs the provider's base URL" do
      assert_raise RuntimeError, ~r/OAUTH_PROVIDER_URL/, fn ->
        sso_config(%{"OAUTH_LOGOUT_URL" => "/logout"})
      end

      config =
        sso_config(%{
          "OAUTH_LOGOUT_URL" => "/logout",
          "OAUTH_PROVIDER_URL" => "https://idp.example.com"
        })

      assert config[:logout_url] == "/logout"
    end

    test "as a relative path stops the boot when the base URL is plain HTTP" do
      base = %{"OAUTH_PROVIDER_URL" => "http://idp.example.com"}

      assert_raise RuntimeError, ~r/must use HTTPS.*OAUTH_PROVIDER_URL/s, fn ->
        base |> Map.put("OAUTH_LOGOUT_URL", "/logout") |> sso_config()
      end

      # Nothing is resolved against the base URL here.
      assert sso_config(base)[:site] == "http://idp.example.com"
    end
  end

  describe "OAUTH_PROMPT" do
    test "takes one value or several" do
      assert sso_config(%{"OAUTH_PROMPT" => "login"})[:prompt] == "login"

      assert sso_config(%{"OAUTH_PROMPT" => " login  consent "})[:prompt] == "login consent"
    end

    test "stops the boot on anything else, `none` included" do
      for prompt <- ["none", "Login", "login none"] do
        assert_raise RuntimeError, ~r/OAUTH_PROMPT must be/, fn ->
          sso_config(%{"OAUTH_PROMPT" => prompt})
        end
      end
    end
  end

  defp sso_config(extra_env) do
    original = System.get_env()

    replace_env(
      original
      |> Map.take(~w(PATH HOME))
      |> Map.merge(@sso_env)
      |> Map.merge(extra_env)
    )

    try do
      {config, _log} = with_log(fn -> Reader.read!(@runtime_exs, env: :dev) end)
      config[:tymeslot][:oauth_provider]
    after
      replace_env(original)
    end
  end

  defp replace_env(env) do
    System.get_env() |> Map.keys() |> Enum.each(&System.delete_env/1)
    System.put_env(env)
  end
end
