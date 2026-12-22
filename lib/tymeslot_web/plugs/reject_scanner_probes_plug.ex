defmodule TymeslotWeb.Plugs.RejectScannerProbesPlug do
  @moduledoc """
  Answers an empty `404 Not Found` to the paths vulnerability scanners try on
  every public site (`/wp-login.php`, `/.env`, `/.git/config`), before the
  request is logged and before the body parsers, the session and the router
  spend any work on it.

  The match is a fixed list. On any segment: an extension of a server
  technology Tymeslot does not run, `.git`, `.env` or a variant of it such as
  `.env.production`. No username or meeting type slug holds a dot, so none of
  these can name a real page. A leading dot alone is no sign of a probe, as
  `/.well-known/` paths are real.

  The remaining names count as the first segment only, since further along they
  may be a meeting type's slug. A first segment may be a host's username, so
  those that would make a valid one are reserved in
  `Tymeslot.Profiles.ReservedPaths`.

  A scan tries hundreds of paths in a row, so only the first probe from a
  source in each window of the `:scanner_probe` limit is logged, as a
  `scanner_probe` security event whose `reason` is the pattern it matched and
  the path it asked for, without the query string.
  Every probe is reported to `Tymeslot.Security.Ban` as evidence against its
  source.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.Security.Ban
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias TymeslotWeb.Helpers.ClientIP

  @script_extensions ~w(.php .asp .aspx .cgi)
  @first_segments ~w(wp-admin wp-includes wp-content phpmyadmin cgi-bin)
  @max_logged_path_bytes 200

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: path_info} = conn, _opts) do
    case path_info |> Enum.map(&normalise/1) |> matched_pattern() do
      nil ->
        conn

      pattern ->
        ip = ClientIP.get(conn)
        Ban.signal(ip, :scanner_probe)
        log_once_per_window(conn, ip, pattern)

        conn
        |> send_resp(404, "")
        |> halt()
    end
  end

  @doc "The names that mark a request as a probe when they are its first path segment."
  @spec first_segments() :: [String.t()]
  def first_segments, do: @first_segments

  # Decoded as the router would, so `/%2Eenv` is no way around the list. Only
  # ASCII is downcased, which leaves bytes that are not valid UTF-8 alone.
  defp normalise(segment), do: segment |> URI.decode() |> String.downcase(:ascii)

  defp matched_pattern([first | _rest]) when first in @first_segments, do: first
  defp matched_pattern(segments), do: Enum.find_value(segments, &segment_pattern/1)

  defp segment_pattern(".git"), do: ".git"
  defp segment_pattern(".env"), do: ".env"
  defp segment_pattern(".env." <> _variant), do: ".env"

  defp segment_pattern(segment),
    do: Enum.find(@script_extensions, &String.ends_with?(segment, &1))

  # The path is the sender's: only printable ASCII is kept (a request path is
  # percent-encoded, so that is all a well-formed one holds), and only so much
  # of it. `request_path` carries no query string.
  defp loggable_path(path) do
    printable = String.replace(path, ~r/[^\x21-\x7E]/, "")
    binary_part(printable, 0, min(byte_size(printable), @max_logged_path_bytes))
  end

  defp log_once_per_window(conn, ip, pattern) do
    if RateLimiter.check(:scanner_probe, ip) == :ok do
      SecurityLogger.log_security_event(
        "scanner_probe",
        %{
          ip_address: ip,
          user_agent: ClientIP.get_user_agent(conn),
          reason: "#{pattern} #{loggable_path(conn.request_path)}"
        },
        :warning
      )
    end
  end
end
