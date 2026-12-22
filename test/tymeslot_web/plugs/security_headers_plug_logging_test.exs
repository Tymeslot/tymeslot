defmodule TymeslotWeb.Plugs.SecurityHeadersPlugLoggingTest do
  # Lowers the global Logger level to prove that no info line is written.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :plugs
  @moduletag :security
  @moduletag sync: :logger

  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Plugs.SecurityHeadersPlug

  import Tymeslot.Factory

  test "a view of a profile with an embed allowlist logs nothing, referrer and all", %{
    conn: conn
  } do
    profile = insert(:profile, username: "embed-log-user", allowed_embed_domains: ["example.com"])

    conn = %{
      conn
      | request_path: "/#{profile.username}",
        req_headers: [{"referer", "https://example.com/offers?customer=ada"} | conn.req_headers]
    }

    LogCapture.attach(logger_level: :info, scope: :test)

    conn = SecurityHeadersPlug.call(conn, allow_embedding: true)

    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "https://example.com"
    assert LogCapture.drain() == []
  end
end
