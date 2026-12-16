defmodule TymeslotWeb.Plugs.RejectScannerProbesPlug do
  @moduledoc """
  Answers an empty `404 Not Found` for paths only a vulnerability scanner asks
  for, such as `/wp-login.php`, `/.env` or `/.git/config`, before the request
  costs a body parse, a session or a route lookup.

  The match is a fixed list. On any segment: an extension of a server
  technology Tymeslot does not run, `.git`, `.env` or a variant of it such as
  `.env.production`. No username or meeting type slug holds a dot, so none of
  these can name a real page. A leading dot alone is no sign of a probe, as
  `/.well-known/` is served.

  The remaining names count as the first segment only, since further along they
  may be a meeting type's slug. A first segment may be a host's username, so
  those that would make a valid one are reserved in
  `Tymeslot.Profiles.ReservedPaths`.

  The first probe from a source is logged as a `scanner_probe` security event
  whose `reason` is the pattern it matched. Further probes stay silent until
  the source has paused for an hour, so a scan leaves one line.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias TymeslotWeb.Helpers.ClientIP

  @extensions ~w(.php .asp .aspx .cgi)
  @first_segments ~w(wp-admin wp-includes wp-content phpmyadmin cgi-bin)

  @log_window_ms :timer.hours(1)

  @doc "The names that mark a request as a probe when they are its first path segment."
  @spec first_segments() :: [String.t()]
  def first_segments, do: @first_segments

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: path_info} = conn, _opts) do
    case path_info |> Enum.map(&normalise/1) |> matched_pattern() do
      nil ->
        conn

      pattern ->
        log_probe(conn, pattern)

        conn
        |> send_resp(404, "")
        |> halt()
    end
  end

  # Decoded as the router would, so `/%2Eenv` is no way around the list. Only
  # ASCII is downcased, which leaves bytes that are not valid UTF-8 alone.
  defp normalise(segment), do: segment |> URI.decode() |> String.downcase(:ascii)

  defp matched_pattern([first | _rest]) when first in @first_segments, do: first

  defp matched_pattern(segments) do
    Enum.find_value(segments, &segment_pattern/1)
  end

  defp segment_pattern(".git"), do: ".git"
  defp segment_pattern(".env"), do: ".env"
  defp segment_pattern(".env." <> _variant), do: ".env"
  defp segment_pattern(segment), do: Enum.find(@extensions, &String.ends_with?(segment, &1))

  defp log_probe(conn, pattern) do
    client_ip = ClientIP.get(conn)

    with :ok <- first_in_window(client_ip) do
      SecurityLogger.log_security_event("scanner_probe", %{
        ip_address: client_ip,
        user_agent: ClientIP.get_user_agent(conn),
        reason: pattern
      })
    end
  end

  # A throttle on the log line, not a limit on the client: every probe is
  # refused whatever this answers.
  defp first_in_window(client_ip) do
    RateLimiter.check_bucket("scanner_probe_log:#{RateLimiter.source_key(client_ip)}",
      limit: 1,
      window_ms: @log_window_ms,
      operation: "scanner probe log",
      log: false
    )
  end
end
