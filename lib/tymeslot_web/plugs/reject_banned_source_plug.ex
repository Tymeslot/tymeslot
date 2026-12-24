defmodule TymeslotWeb.Plugs.RejectBannedSourcePlug do
  @moduledoc """
  Answers `429 Too Many Requests`, with a `retry-after` header, to every request
  from a source `Tymeslot.Security.Ban` has banned, before anything else spends
  work on it.

  The body is a page telling the visitor that the pause ends by itself and when
  (`TymeslotWeb.Plugs.RejectBannedSourcePlug.Page`), since whoever shares an
  address with the offender is refused too. A request that asks for JSON and
  not for HTML gets the JSON error body instead. Neither says what earned the
  ban, which would tell a scanner which probe gave it away.

  The paths machines call on behalf of many accounts always pass: the
  healthcheck, the Stripe and calendar provider webhooks, Zoom's
  deauthorisation, Telegram's bot webhook, and the free/busy and meeting
  calendar feeds, which Google and Outlook fetch from shared addresses. A ban
  that caught a provider's shared address must not cut off its deliveries or
  fetches for every other account.

  LiveView sockets are dispatched ahead of every endpoint plug, so
  `TymeslotWeb.LiveSocket` enforces bans on them itself.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.Security.Ban
  alias TymeslotWeb.ErrorJSON
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Plugs.RejectBannedSourcePlug.Page

  @exempt_prefixes [
    ["healthcheck"],
    ["webhooks"],
    ["auth", "zoom", "deauthorize"],
    ["api", "telegram"]
  ]

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: path_info} = conn, _opts) do
    if exempt?(path_info), do: conn, else: enforce(conn)
  end

  # The calendar feeds, matched by the whole shape of their routes.
  defp exempt?(["free-busy", _token]), do: true
  defp exempt?([_username, "meeting", _meeting_uid, "calendar.ics"]), do: true
  defp exempt?(["seat", _token, "calendar.ics"]), do: true
  defp exempt?(["guest", _token, "calendar.ics"]), do: true
  defp exempt?(path_info), do: Enum.any?(@exempt_prefixes, &List.starts_with?(path_info, &1))

  defp enforce(conn) do
    case Ban.check(ClientIP.get(conn), %{
           user_agent: ClientIP.get_user_agent(conn),
           surface: :http
         }) do
      :ok ->
        conn

      {:banned, retry_after_ms} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(ceil(retry_after_ms / 1000)))
        |> put_resp_header("cache-control", "no-store")
        |> refuse(retry_after_ms)
        |> halt()
    end
  end

  defp refuse(conn, retry_after_ms) do
    if wants_json?(conn) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(429, Jason.encode_to_iodata!(ErrorJSON.render("429.json", %{})))
    else
      conn
      |> put_resp_content_type("text/html")
      |> send_resp(429, Page.render(conn, retry_after_ms))
    end
  end

  # `Phoenix.Controller.accepts/2` needs the parsed query string, which a
  # request refused this early does not have.
  defp wants_json?(conn) do
    accept = conn |> get_req_header("accept") |> Enum.join(",") |> String.downcase()
    String.contains?(accept, "application/json") and not String.contains?(accept, "text/html")
  end
end
