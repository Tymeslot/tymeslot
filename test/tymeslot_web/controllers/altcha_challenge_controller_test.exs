defmodule TymeslotWeb.AltchaChallengeControllerTest do
  # async: false: the rate-limit table is shared and cleared per test.
  use TymeslotWeb.ConnCase, async: false

  @moduletag :security
  @moduletag :controllers

  alias Tymeslot.Security.RateLimiter

  setup do
    RateLimiter.clear_all()
    :ok
  end

  test "GET /altcha/challenge returns a signed challenge", %{conn: conn} do
    conn = get(conn, "/altcha/challenge")
    body = json_response(conn, 200)

    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert body["parameters"]["algorithm"] == "PBKDF2/SHA-256"
    assert is_integer(body["parameters"]["expiresAt"])
    assert byte_size(body["signature"]) > 0
  end

  test "the 121st request in a minute is rate limited", %{conn: conn} do
    for _attempt <- 1..120, do: assert(get(conn, "/altcha/challenge").status == 200)

    conn = get(conn, "/altcha/challenge")

    assert json_response(conn, 429) == %{"error" => "rate_limited"}
  end
end
