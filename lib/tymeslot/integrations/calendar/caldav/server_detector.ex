defmodule Tymeslot.Integrations.Calendar.CalDAV.ServerDetector do
  @moduledoc """
  Detects which CalDAV server implementation a URL belongs to.

  Classification is by URL alone: the hostname and the well-known path each
  implementation serves its DAV endpoint under. `CalDAV.Provider.new/1` uses the
  result to pick the path-construction rules for that server, falling back to
  generic CalDAV handling for anything unrecognised.

  ## Supported Server Types

  - **Radicale**: Detected via hostname "radicale" or port 5232 (exact match)
  - **Nextcloud**: Detected via hostname "nextcloud" or paths `/remote.php/dav`, `/remote.php/webdav`
  - **ownCloud**: Detected via hostname "owncloud" or legacy path `/remote.php/caldav`
  - **Baikal**: Detected via hostname "baikal" or paths `/dav.php` (modern 0.4.x+), `/cal.php` (legacy 0.3.x)
    - Returns `:baikal` for modern installations with `/dav.php`
    - Returns `:baikal_legacy` for older installations with `/cal.php`
  - **SabreDAV**: Detected via hostname "sabre" or path `/server.php`
  - **Zimbra**: Detected via hostname "zimbra" or paths `/dav/`, `/principals/users/`, `/home/` (legacy)
  - **mailbox.org**: Detected via hostname "mailbox.org"
  - **Open-Xchange**: Detected via a calendar collection segment in the path
    (see `open_xchange_path?/1`), which is how an Open-Xchange server other
    than mailbox.org is recognised
  - **cPanel**: Detected via its `cpcalendars.` proxy subdomain or the
    calendar server's own ports, 2079 and 2080 (exact match)
  - **Generic**: Fallback for unrecognized CalDAV servers
  """

  @type server_type ::
          :radicale
          | :nextcloud
          | :owncloud
          | :baikal
          | :baikal_legacy
          | :sabredav
          | :zimbra
          | :mailbox_org
          | :open_xchange
          | :apple
          | :cpanel
          | :generic

  @doc """
  The provider a client for a server at `base_url` carries: the server type
  detected from the URL (`/remote.php/dav` is Nextcloud, for one), or plain
  `:caldav` for a server nothing identifies.

  The client's calls run through a host breaker keyed by this provider, so
  this is also how that breaker is found again; see
  `Tymeslot.Infrastructure.CalendarCircuitBreaker.breaker_key/2`.
  """
  @spec client_provider(String.t() | nil) :: atom()
  def client_provider(base_url) when is_binary(base_url) do
    case detect_from_url(base_url) do
      # Use detected server types for proper path handling
      server_type
      when server_type in [
             :radicale,
             :nextcloud,
             :owncloud,
             :baikal,
             :baikal_legacy,
             :sabredav,
             :zimbra
           ] ->
        server_type

      # Fall back to generic caldav for unknown servers
      _other ->
        :caldav
    end
  end

  def client_provider(_base_url), do: :caldav

  @doc """
  Detects the server type from a base URL.

  Uses a two-phase detection strategy:
  1. Hostname-based detection (most reliable and specific)
  2. Path-based detection with explicit patterns (fallback)

  Note: Path-based detection checks are order-dependent. More specific patterns
  (e.g., `/dav.php`) must be checked before general patterns (e.g., `/dav/`)
  to avoid false positives.

  ## Examples

      iex> ServerDetector.detect_from_url("https://radicale.example.com:5232")
      :radicale

      iex> ServerDetector.detect_from_url("https://cloud.example.com/remote.php/dav")
      :nextcloud

      iex> ServerDetector.detect_from_url("https://cal.example.com/cal.php")
      :baikal_legacy
  """
  @spec detect_from_url(String.t()) :: server_type()
  def detect_from_url(url) when is_binary(url) do
    url_lower = String.downcase(url)

    # Phase 1: hostname-based detection (most reliable; hostname matches are
    # explicit and unambiguous). Phase 2: path-based detection with explicit
    # exclusions. Anything unrecognised by both is generic CalDAV.
    with nil <- detect_by_hostname(url_lower),
         nil <- detect_by_path(url, url_lower) do
      :generic
    end
  end

  @doc """
  Detects server type based on hostname patterns.

  Hostname detection is the most reliable method as hostnames are
  typically unique to each server type.
  """
  @spec detect_by_hostname(String.t()) ::
          :radicale
          | :nextcloud
          | :owncloud
          | :baikal
          | :sabredav
          | :zimbra
          | :mailbox_org
          | :apple
          | :cpanel
          | nil
  def detect_by_hostname(url_lower) when is_binary(url_lower) do
    cond do
      String.contains?(url_lower, "radicale") -> :radicale
      String.contains?(url_lower, "nextcloud") -> :nextcloud
      String.contains?(url_lower, "owncloud") -> :owncloud
      String.contains?(url_lower, "baikal") -> :baikal
      String.contains?(url_lower, "sabre") -> :sabredav
      String.contains?(url_lower, "zimbra") -> :zimbra
      String.contains?(url_lower, "mailbox.org") -> :mailbox_org
      String.contains?(url_lower, "icloud.com") -> :apple
      String.contains?(url_lower, "cpcalendars.") -> :cpanel
      true -> nil
    end
  end

  @doc """
  Detects server type based on URL path patterns with explicit exclusions.

  IMPORTANT: Check order matters! More specific patterns (e.g., `/dav.php`, `/remote.php/dav`)
  must be checked before more general patterns (e.g., `/dav/`) to prevent false positives.

  Each path pattern includes exclusions to avoid conflicts between similar patterns.
  """
  @spec detect_by_path(String.t(), String.t()) ::
          :radicale
          | :nextcloud
          | :owncloud
          | :baikal
          | :baikal_legacy
          | :sabredav
          | :zimbra
          | :open_xchange
          | :cpanel
          | nil
  def detect_by_path(url, url_lower) when is_binary(url) and is_binary(url_lower) do
    cond do
      # Radicale: port 5232 is highly specific (exact match only)
      port_in?(url, [5232]) ->
        :radicale

      port_in?(url, [2079, 2080]) ->
        :cpanel

      # PHP-based servers with specific path patterns
      php_server = detect_php_based_servers(url_lower) ->
        php_server

      # Checked before Zimbra, whose `/principals/users/` pattern an
      # Open-Xchange principal URL would otherwise match
      open_xchange_path?(url) ->
        :open_xchange

      # Zimbra-specific patterns
      zimbra_pattern = detect_zimbra_patterns(url_lower) ->
        zimbra_pattern

      true ->
        nil
    end
  end

  @doc """
  Whether `path_or_url` addresses an Open-Xchange calendar collection.

  Open-Xchange (the server behind mailbox.org, and behind many hosted mail
  suites under their own domain) names each calendar collection after its
  folder id, `cal://0/<n>`, base64url-encoded without padding:
  `/caldav/Y2FsOi8vMC8zMg/` is `cal://0/32`. A path segment that decodes to a
  `cal://` id is therefore that server's own naming. It holds whatever the
  hostname, and costs no request, because every connected integration already
  carries the collection paths discovery returned.

  ## Examples

      iex> ServerDetector.open_xchange_path?("/caldav/Y2FsOi8vMC8zMg/")
      true

      iex> ServerDetector.open_xchange_path?("/remote.php/dav/calendars/user/personal/")
      false
  """
  @spec open_xchange_path?(String.t()) :: boolean()
  def open_xchange_path?(path_or_url) when is_binary(path_or_url) do
    path_or_url
    |> URI.parse()
    |> Map.get(:path)
    |> Kernel.||("")
    |> String.split("/", trim: true)
    |> Enum.any?(&open_xchange_folder_segment?/1)
  end

  defp open_xchange_folder_segment?(segment) do
    case Base.url_decode64(String.trim_trailing(segment, "="), padding: false) do
      {:ok, "cal://" <> _folder} -> true
      _other -> false
    end
  end

  # Helper to detect exact port 5232 (not substrings like :15232)
  defp port_in?(url, ports), do: URI.parse(url).port in ports

  # Detects PHP-based CalDAV servers (Nextcloud, ownCloud, Baikal, SabreDAV)
  defp detect_php_based_servers(url_lower) do
    cond do
      # Nextcloud: /remote.php/webdav (legacy, NC-specific)
      String.contains?(url_lower, "/remote.php/webdav") ->
        :nextcloud

      # ownCloud: /remote.php/caldav (legacy, OC-specific)
      String.contains?(url_lower, "/remote.php/caldav") ->
        :owncloud

      # Nextcloud/ownCloud: /remote.php/dav (modern, shared)
      # Default to Nextcloud as it's more common
      String.contains?(url_lower, "/remote.php/dav") ->
        :nextcloud

      # Baikal: /dav.php (modern Baikal 0.4.x+)
      String.contains?(url_lower, "/dav.php") ->
        :baikal

      # Baikal: /cal.php (legacy 0.3.x and earlier)
      String.contains?(url_lower, "/cal.php") ->
        :baikal_legacy

      # SabreDAV: /server.php
      String.contains?(url_lower, "/server.php") ->
        :sabredav

      true ->
        nil
    end
  end

  # Detects Zimbra-specific URL patterns
  defp detect_zimbra_patterns(url_lower) do
    cond do
      # Zimbra: /principals/users/ (highly specific to Zimbra)
      String.contains?(url_lower, "/principals/users/") ->
        :zimbra

      # Zimbra: /home/ (legacy Zimbra pattern)
      # Exclude: owncloud hostnames to avoid false positives
      String.contains?(url_lower, "/home/") and not String.contains?(url_lower, "owncloud") ->
        :zimbra

      # Zimbra: /dav/ (most common modern pattern)
      # Exclude other servers' specific patterns (checked in PHP detection)
      detect_zimbra_dav_pattern(url_lower) ->
        :zimbra

      true ->
        nil
    end
  end

  # Detects Zimbra's /dav/ pattern with proper exclusions
  defp detect_zimbra_dav_pattern(url_lower) do
    String.contains?(url_lower, "/dav/") and
      not String.contains?(url_lower, "/dav.php") and
      not String.contains?(url_lower, "/cal.php") and
      not String.contains?(url_lower, "/remote.php")
  end
end
