defmodule TymeslotWeb.Plugs.SessionPlugTest do
  use ExUnit.Case, async: true

  @moduletag :plugs
  @moduletag :auth

  import Plug.Conn
  import Plug.Test

  alias TymeslotWeb.Plugs.SessionPlug

  # Stand-ins for the endpoint's configured URL, which is fixed for the whole
  # suite: the plug reads only its scheme.
  defmodule HttpsEndpoint do
    @spec struct_url() :: URI.t()
    def struct_url, do: URI.parse("https://cal.example.com")
  end

  defmodule HttpEndpoint do
    @spec struct_url() :: URI.t()
    def struct_url, do: URI.parse("http://192.168.1.10:4000")
  end

  @opts SessionPlug.init(
          store: :cookie,
          key: "_tymeslot_key",
          signing_salt: "session_plug_test",
          same_site: "Lax",
          http_only: true
        )

  defp session_cookie(endpoint) do
    conn =
      conn(:get, "/")
      |> put_private(:phoenix_endpoint, endpoint)
      |> Map.put(:secret_key_base, String.duplicate("k", 64))
      |> SessionPlug.call(@opts)
      |> fetch_session()
      |> put_session(:user_token, "token")
      |> send_resp(200, "")

    assert [cookie] =
             conn |> get_resp_header("set-cookie") |> Enum.filter(&(&1 =~ "_tymeslot_key="))

    cookie
  end

  test "marks the session cookie Secure behind an https URL" do
    assert session_cookie(HttpsEndpoint) =~ ~r/;\s*secure/i
  end

  test "leaves Secure off when the configured URL is plain http" do
    cookie = session_cookie(HttpEndpoint)

    refute cookie =~ ~r/;\s*secure/i
    assert cookie =~ ~r/;\s*HttpOnly/i
    assert cookie =~ ~r/;\s*SameSite=Lax/i
  end
end
