defmodule TymeslotWeb.Plugs.RejectBannedSourcePlug do
  @moduledoc """
  Answers `429 Too Many Requests`, with a `retry-after` header, to every request
  from a source `Tymeslot.Security.Ban` has banned, before anything else spends
  work on it.

  The paths machines call on behalf of many accounts always pass: the
  healthcheck, the Stripe and calendar provider webhooks, Zoom's
  deauthorisation and Telegram's bot webhook. A ban that caught a provider's
  shared address must not cut off its deliveries for every other account.

  LiveView sockets are dispatched ahead of every endpoint plug, so
  `TymeslotWeb.LiveSocket` enforces bans on them itself.
  """

  @behaviour Plug

  import Plug.Conn

  alias Plug.Conn.Status
  alias Tymeslot.Security.Ban
  alias TymeslotWeb.Helpers.ClientIP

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
    if Enum.any?(@exempt_prefixes, &List.starts_with?(path_info, &1)),
      do: conn,
      else: enforce(conn)
  end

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
        |> send_resp(429, Status.reason_phrase(429))
        |> halt()
    end
  end
end
