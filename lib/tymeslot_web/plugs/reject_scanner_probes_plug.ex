defmodule TymeslotWeb.Plugs.RejectScannerProbesPlug do
  @moduledoc """
  Answers an empty `404 Not Found` to the paths vulnerability scanners try on
  every public site (`/wp-login.php`, `/.env`, `/.git/config`), before the body
  parsers, the session and the router spend any work on them.

  The list is short and exact on purpose. The first segment of a booking link
  is a username its host chose, and `/.well-known/` paths are real, so a looser
  rule (a leading dot, "contains `admin`") would take down working pages. The
  first segments that are valid usernames are reserved in
  `Tymeslot.Profiles.ReservedPaths`.

  A scan tries hundreds of paths in a row, so only the first probe from a
  source in each window of the `:scanner_probe` limit is logged, as a
  `scanner_probe` security event.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias TymeslotWeb.Helpers.ClientIP

  @script_extensions ~w(.php .asp .aspx .cgi)
  @first_segments ~w(.env .git wp-admin wp-includes wp-content phpmyadmin cgi-bin)

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: path_info} = conn, _opts) do
    if probe?(path_info) do
      log_once_per_window(conn)

      conn
      |> send_resp(404, "")
      |> halt()
    else
      conn
    end
  end

  @doc "Whether a request path, as `conn.path_info`, is a known scanner probe."
  @spec probe?([String.t()]) :: boolean()
  def probe?([]), do: false

  def probe?([first | _rest] = path_info) do
    String.downcase(first) in @first_segments or Enum.any?(path_info, &script?/1)
  end

  @doc "The first path segments that mark a request as a probe."
  @spec first_segments() :: [String.t()]
  def first_segments, do: @first_segments

  defp script?(segment), do: segment |> String.downcase() |> String.ends_with?(@script_extensions)

  defp log_once_per_window(conn) do
    ip = ClientIP.get(conn)

    if RateLimiter.check(:scanner_probe, ip) == :ok do
      SecurityLogger.log_security_event(
        "scanner_probe",
        %{
          ip_address: ip,
          user_agent: ClientIP.get_user_agent(conn),
          additional_data: %{path: conn.request_path}
        },
        :warning
      )
    end
  end
end
