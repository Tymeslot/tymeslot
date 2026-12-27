defmodule TymeslotWeb.FreebusyController do
  @moduledoc """
  Serves a profile's public free/busy feed as iCalendar `VFREEBUSY`.

  The route is unauthenticated — access is gated solely by the unguessable
  per-profile token in the URL. Responses are rate-limited per client IP. An
  unknown or disabled token returns 404 so the endpoint reveals nothing about
  which tokens exist.

  While the busy time of one of the profile's calendars is unknown it answers
  503 with `Retry-After`, not a feed that would show that time as free. That
  answer must not be cached, or it would outlast its cause.
  """

  use TymeslotWeb, :controller
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.FreeBusy
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Helpers.ClientIP

  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, %{"token" => token}) do
    case RateLimiter.check(:freebusy, ClientIP.get(conn)) do
      :ok ->
        serve(conn, token)

      {:error, :rate_limited, _message} ->
        conn |> put_resp_content_type("text/plain") |> send_resp(429, "")
    end
  end

  defp serve(conn, token) do
    case FreeBusy.get_profile_by_token(token) do
      {:ok, profile} ->
        send_feed(conn, FreeBusy.feed(profile))

      {:error, :not_found} ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, "")
    end
  end

  defp send_feed(conn, {:ok, feed}),
    do: conn |> put_resp_content_type("text/calendar") |> send_resp(200, feed)

  defp send_feed(conn, {:error, {:retry_after, seconds}}) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(seconds))
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("text/plain")
    |> send_resp(503, "")
  end
end
