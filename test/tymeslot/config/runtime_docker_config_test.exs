defmodule Tymeslot.Config.RuntimeDockerConfigTest do
  @moduledoc """
  Pins the URL a Docker deployment generates links with, the WebSocket origins
  it accepts, and the defaults its image supplies, by evaluating the production
  block of `config/runtime.exs` under a controlled environment.

  The process environment is replaced wholesale for each read, so whatever
  the developer's shell exports cannot change the outcome, and restored
  straight afterwards. That is why the module is `async: false`.
  """

  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag sync: :system_env

  import ExUnit.CaptureLog

  alias Config.Reader
  alias Tymeslot.Infrastructure.Logging.JsonFormatter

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

    test "refuses to boot on a PORT that is not a port number, naming the variable" do
      assert_raise ArgumentError, ~r/PORT must be a port number from 1 to 65535/, fn ->
        url_config(%{"PHX_HOST" => "127.0.0.1", "PORT" => "http"})
      end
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

  describe "URL_PORT" do
    test "puts the listening port in the links of a LAN install with no proxy" do
      assert url_config(%{
               "PHX_HOST" => "192.168.1.10",
               "URL_SCHEME" => "http",
               "URL_PORT" => "4000"
             }) == [host: "192.168.1.10", port: 4000, scheme: "http"]
    end

    test "puts the host side of a port mapping in a loopback host's links" do
      assert url_config(%{"PHX_HOST" => "localhost", "URL_PORT" => "8080"}) ==
               [host: "localhost", port: 8080, scheme: "http"]
    end

    for blank <- ["", "  "] do
      test "leaves the default port when blank (#{inspect(blank)})" do
        assert url_config(%{"PHX_HOST" => "cal.example.com", "URL_PORT" => unquote(blank)}) ==
                 [host: "cal.example.com", port: 443, scheme: "https"]
      end
    end

    test "accepts the ends of the port range" do
      assert url_config(%{"PHX_HOST" => "localhost", "URL_PORT" => "1"})[:port] == 1
      assert url_config(%{"PHX_HOST" => "localhost", "URL_PORT" => "65535"})[:port] == 65_535
    end

    for invalid <- ["abc", "0", "65536", "99999", "-1", "8080x", "80.5"] do
      test "refuses to boot on #{inspect(invalid)}, naming the variable" do
        assert_raise ArgumentError, ~r/URL_PORT must be a port number from 1 to 65535/, fn ->
          url_config(%{"PHX_HOST" => "localhost", "URL_PORT" => unquote(invalid)})
        end
      end
    end
  end

  # Compose passes an empty `KEY=` line in `.env` through as an empty string.
  describe "a blank URL_SCHEME" do
    for blank <- ["", "  "] do
      test "gives the default https links (#{inspect(blank)})" do
        assert url_config(%{"PHX_HOST" => "cal.example.com", "URL_SCHEME" => unquote(blank)}) ==
                 [host: "cal.example.com", port: 443, scheme: "https"]
      end

      test "gives the default http links on a loopback host (#{inspect(blank)})" do
        assert url_config(%{"PHX_HOST" => "localhost", "URL_SCHEME" => unquote(blank)}) ==
                 [host: "localhost", port: 4000, scheme: "http"]
      end
    end
  end

  describe "the accepted WebSocket origins" do
    for host <- ["localhost", "127.0.0.1", "::1"], port <- ["4000", "8080"] do
      test "cover every loopback name on the listening port for PHX_HOST=#{host} PORT=#{port}" do
        origins = origins(%{"PHX_HOST" => unquote(host), "PORT" => unquote(port)})

        for name <- ["localhost", "127.0.0.1", "[::1]"], scheme <- ["http", "https"] do
          assert "#{scheme}://#{name}:#{unquote(port)}" in origins
        end

        assert "http://localhost:4000" in origins
        # Phoenix raises on an origin it can read no host from.
        assert Enum.filter(origins, &(URI.parse(&1).host in [nil, ""])) == []
      end
    end

    test "for any other host are the host itself, on the listening port too, and localhost:4000" do
      assert origins(%{"PHX_HOST" => "cal.example.com", "PORT" => "8080"}) == [
               "https://cal.example.com",
               "http://cal.example.com",
               "http://cal.example.com:8080",
               "https://cal.example.com:8080",
               "http://localhost:4000",
               "https://localhost:4000"
             ]
    end

    test "accept a LAN host on its listening port and refuse another host there" do
      origins = origins(%{"PHX_HOST" => "192.168.1.10", "PORT" => "4000"})

      assert "http://192.168.1.10:4000" in origins
      refute "http://192.168.1.11:4000" in origins
      refute Enum.any?(origins, &(URI.parse(&1).host not in ["192.168.1.10", "localhost"]))
    end

    test "accept the host on URL_PORT" do
      origins =
        origins(%{"PHX_HOST" => "localhost", "PORT" => "4000", "URL_PORT" => "8080"})

      assert "http://localhost:8080" in origins
      assert "http://127.0.0.1:8080" in origins
    end

    test "put an IPv6 host in brackets" do
      origins = origins(%{"PHX_HOST" => "fd00::10", "PORT" => "4000"})

      assert "http://[fd00::10]:4000" in origins
      # Phoenix raises on an origin it can read no host from.
      assert Enum.filter(origins, &(URI.parse(&1).host in [nil, ""])) == []
    end

    test "keep a port written into PHX_HOST outside brackets" do
      origins = origins(%{"PHX_HOST" => "cal.example.com:8443"})

      assert "https://cal.example.com:8443" in origins
      refute Enum.any?(origins, &String.contains?(&1, "["))
    end

    test "are WS_ALLOWED_ORIGINS alone when it is set" do
      assert origins(%{
               "PHX_HOST" => "localhost",
               "PORT" => "8080",
               "WS_ALLOWED_ORIGINS" => "https://a.example.com, https://b.example.com"
             }) == ["https://a.example.com", "https://b.example.com"]
    end

    test "ignore empty entries in WS_ALLOWED_ORIGINS" do
      assert origins(%{
               "PHX_HOST" => "cal.example.com",
               "WS_ALLOWED_ORIGINS" => "https://a.example.com,, https://b.example.com,"
             }) == ["https://a.example.com", "https://b.example.com"]
    end

    # An empty list would refuse every browser, so commas alone count as blank.
    for blank <- ["", "  ", ",", " , "] do
      test "are the default ones when WS_ALLOWED_ORIGINS is #{inspect(blank)}" do
        assert origins(%{
                 "PHX_HOST" => "cal.example.com",
                 "WS_ALLOWED_ORIGINS" => unquote(blank)
               }) == [
                 "https://cal.example.com",
                 "http://cal.example.com",
                 "http://cal.example.com:4000",
                 "https://cal.example.com:4000",
                 "http://localhost:4000",
                 "https://localhost:4000"
               ]
      end
    end
  end

  test "stdout has the same log lines as the rotating log file" do
    config = runtime_config(%{"PHX_HOST" => "cal.example.com"})

    assert config[:logger][:default_handler] == [formatter: JsonFormatter.new()]
  end

  describe "the trusted proxy ranges" do
    test "are TRUSTED_PROXIES alone off Railway" do
      assert docker_config(%{
               "PHX_HOST" => "cal.example.com",
               "TRUSTED_PROXIES" => "173.245.48.0/20"
             })[
               :trusted_proxies
             ] == ["173.245.48.0/20"]

      assert docker_config(%{"PHX_HOST" => "cal.example.com"})[:trusted_proxies] == []
    end

    test "add Railway's edge range on Railway, alongside TRUSTED_PROXIES" do
      railway = %{"PHX_HOST" => "cal.example.com", "RAILWAY_ENVIRONMENT_ID" => "env-1"}

      assert docker_config(railway)[:trusted_proxies] == ["100.64.0.0/10"]

      assert docker_config(Map.put(railway, "TRUSTED_PROXIES", "173.245.48.0/20"))[
               :trusted_proxies
             ] == ["173.245.48.0/20", "100.64.0.0/10"]
    end
  end

  describe "TRUST_PRIVATE_PEERS" do
    test "leaves private peers trusted unless it is turned off" do
      assert docker_config(%{"PHX_HOST" => "cal.example.com"})[:trust_private_peers] == true

      assert docker_config(%{"PHX_HOST" => "cal.example.com", "TRUST_PRIVATE_PEERS" => "false"})[
               :trust_private_peers
             ] == false
    end

    test "stops the boot on a misspelt value" do
      assert_raise ArgumentError, ~r/TRUST_PRIVATE_PEERS/, fn ->
        docker_config(%{"PHX_HOST" => "cal.example.com", "TRUST_PRIVATE_PEERS" => "flase"})
      end
    end
  end

  # What a `docker exec` shell has on an install that sets none of these: the
  # image's own ENV lines, and no entrypoint exports.
  describe "in the Docker image with no host or email variables" do
    @exec_env %{
      "TYMESLOT_DOCKER_IMAGE" => "true",
      "PHX_HOST" => nil,
      "EMAIL_ADAPTER" => nil,
      "EMAIL_FROM_ADDRESS" => nil,
      "EMAIL_FROM_NAME" => nil
    }

    test "the configuration loads with the image's defaults" do
      config = docker_config(@exec_env)

      assert config[Tymeslot.Mailer][:adapter] == Swoosh.Adapters.Test
      assert config[:email][:from_email] == "hello@localhost"
      assert config[:email][:from_name] == "Tymeslot"
      assert config[TymeslotWeb.Endpoint][:url][:host] == "localhost"
      assert config[Tymeslot.Repo][:pool_size] == 10
    end

    @tag :tmp_dir
    test "a .env file still wins over them", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, ".env"), "EMAIL_ADAPTER=smtp\nSMTP_HOST=smtp.example.com\n")

      config = docker_config(Map.put(@exec_env, "RELEASE_ROOT", tmp_dir))

      assert config[Tymeslot.Mailer][:adapter] == Tymeslot.Mailer.SMTPAdapter
      assert config[Tymeslot.Mailer][:relay] == "smtp.example.com"
    end

    test "a release outside the image refuses to load instead" do
      env = %{@exec_env | "TYMESLOT_DOCKER_IMAGE" => nil, "PHX_HOST" => "cal.example.com"}

      assert_raise ArgumentError, ~r/SMTP_HOST is not set/, fn -> docker_config(env) end
    end
  end

  defp url_config(extra_env), do: docker_config(extra_env)[TymeslotWeb.Endpoint][:url]

  defp origins(extra_env), do: docker_config(extra_env)[TymeslotWeb.Endpoint][:check_origin]

  defp docker_config(extra_env), do: runtime_config(extra_env)[:tymeslot]

  # A nil value leaves the variable unset.
  defp runtime_config(extra_env) do
    original = System.get_env()

    replace_env(
      original
      |> Map.take(~w(PATH HOME))
      |> Map.merge(@base_env)
      |> Map.merge(extra_env)
      |> Map.reject(fn {_name, value} -> is_nil(value) end)
    )

    try do
      {config, _log} = with_log(fn -> Reader.read!(@runtime_exs, env: :prod) end)
      config
    after
      replace_env(original)
    end
  end

  defp replace_env(env) do
    System.get_env() |> Map.keys() |> Enum.each(&System.delete_env/1)
    System.put_env(env)
  end
end
