defmodule TymeslotWeb.AltchaChallengeController do
  @moduledoc """
  Serves ALTCHA proof-of-work challenges to the booking widget.

  Challenges are issued whatever the bot-protection provider setting is, so
  switching the provider on never has to wait for a deploy. Each one is signed
  and priced by the live difficulty setting, and the endpoint is rate limited
  per client address: a challenge costs the visitor work, not us, but an open
  endpoint would still be free to flood.
  """

  use TymeslotWeb, :controller

  alias Tymeslot.Security.Captcha.Altcha
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Helpers.ClientIP

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    case RateLimiter.check(:altcha_challenge, ClientIP.get(conn)) do
      :ok ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(Altcha.create_challenge()))

      {:error, :rate_limited, _message} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(429)
        |> json(%{error: "rate_limited"})
    end
  end
end
