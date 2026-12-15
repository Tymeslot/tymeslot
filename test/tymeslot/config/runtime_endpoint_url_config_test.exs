defmodule Tymeslot.Config.RuntimeEndpointUrlConfigTest do
  @moduledoc """
  Pins the URL a Docker deployment generates links with, by evaluating the
  production block of `config/runtime.exs` under a controlled environment.

  The process environment is replaced wholesale for each read, so whatever
  the developer's shell exports cannot change the outcome, and restored
  straight afterwards. That is why the module is `async: false`.
  """

  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: :system_env

  import ExUnit.CaptureLog

  alias Config.Reader

  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  # The least a production boot needs to get past the checks ahead of the
  # endpoint block. URL_SCHEME stays unset unless a test sets it, so the host
  # alone decides the default; RELEASE_ROOT points the dotenv search away from
  # a developer's own `.env` in the checkout.
  @base_env %{
    "DEPLOYMENT_TYPE" => "docker",
    "RELEASE_ROOT" => Path.join(System.tmp_dir!(), "tymeslot-no-release-root"),
    "PORT" => "4000",
    "SECRET_KEY_BASE" => String.duplicate("a", 64),
    "DATABASE_URL" => "ecto://user:pass@db.example.com/tymeslot",
    "EMAIL_ADAPTER" => "test",
    "EMAIL_FROM_ADDRESS" => "noreply@example.com",
    "EMAIL_FROM_NAME" => "Tymeslot"
  }

  setup do
    original = System.get_env()
    on_exit(fn -> replace_env(original) end)
  end

  describe "a loopback PHX_HOST" do
    test "generates http links on the listening port" do
      assert url_config(%{"PHX_HOST" => "localhost"}) ==
               [host: "localhost", port: 4000, scheme: "http"]
    end

    test "follows PORT" do
      assert url_config(%{"PHX_HOST" => "127.0.0.1", "PORT" => "4100"})[:port] == 4100
    end

    test "still honours URL_SCHEME=https, on the standard port" do
      assert url_config(%{"PHX_HOST" => "localhost", "URL_SCHEME" => "https"}) ==
               [host: "localhost", port: 443, scheme: "https"]
    end
  end

  describe "any other PHX_HOST" do
    test "generates https links without a port, for a reverse proxy" do
      assert url_config(%{"PHX_HOST" => "cal.example.com"}) ==
               [host: "cal.example.com", port: 443, scheme: "https"]
    end

    test "generates http links on port 80 with URL_SCHEME=http" do
      assert url_config(%{"PHX_HOST" => "cal.example.com", "URL_SCHEME" => "http"}) ==
               [host: "cal.example.com", port: 80, scheme: "http"]
    end
  end

  defp url_config(extra_env) do
    original = System.get_env()

    replace_env(
      original
      |> Map.take(~w(PATH HOME))
      |> Map.merge(@base_env)
      |> Map.merge(extra_env)
    )

    try do
      {config, _log} = with_log(fn -> Reader.read!(@runtime_exs, env: :prod) end)
      config[:tymeslot][TymeslotWeb.Endpoint][:url]
    after
      replace_env(original)
    end
  end

  defp replace_env(env) do
    System.get_env() |> Map.keys() |> Enum.each(&System.delete_env/1)
    System.put_env(env)
  end
end
