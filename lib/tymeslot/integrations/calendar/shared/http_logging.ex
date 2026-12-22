defmodule Tymeslot.Integrations.Calendar.Shared.HttpLogging do
  @moduledoc """
  Redaction helpers shared by the calendar transports' log lines.

  A URL on these paths is one the user typed or one a server handed back.
  Either can carry credentials in its userinfo, and its host and path name the
  customer's own server and account; a response body on them is mailbox
  content. Both are reduced here rather than in each transport, because
  a hardening fix applied to one copy of a redaction helper silently misses the
  other, and the copy that missed it is the one that leaks.
  """

  alias Tymeslot.Infrastructure.Logging.{HostLabel, Redactor}

  # Enough of an unmodelled error body to carry the server's explanation (they
  # answer 4xx with a short XML or plain-text sentence) without pouring a whole
  # response into the logs.
  @body_excerpt_chars 500

  # Path segments that say which part of a CalDAV server was asked for and are
  # the same on every installation.
  @structural_segments ~w(
    .well-known cal.php caldav calendar calendars dav dav.php home principals
    public-calendars remote.php users webdav
  )

  @doc """
  Reduces a URL to what a log line may carry.

  Scheme and host by default, the host as its `HostLabel.label/1`.
  `include_path: true` adds the path, for transports where it names the
  resource that failed: the segments every CalDAV server shares stay readable
  and any other, such as a username or an event's UID, becomes its
  `Redactor.fingerprint/1`. Anything else the URL carried, userinfo above all,
  is dropped by rebuilding the string from the parts rather than by editing it.

  A URL with no scheme or no host, which is what a hostname typed into a
  configuration field parses as, yields `"(unparseable url)"`. `URI.parse/1`
  does not raise, so this is a fallback rather than a guard: the error paths
  that call it must not themselves fail over a malformed URL.
  """
  @spec loggable_url(String.t(), keyword()) :: String.t()
  def loggable_url(url, opts \\ []) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        origin = "#{scheme}://#{HostLabel.label(host)}"

        if Keyword.get(opts, :include_path, false),
          do: origin <> loggable_path(uri.path),
          else: origin

      _unparseable ->
        "(unparseable url)"
    end
  end

  defp loggable_path(nil), do: ""

  defp loggable_path(path),
    do: path |> String.split("/") |> Enum.map_join("/", &loggable_segment/1)

  defp loggable_segment(segment) when segment == "" or segment in @structural_segments,
    do: segment

  # The extension is kept because it tells an event from a collection.
  defp loggable_segment(segment) do
    case Path.extname(segment) do
      ".ics" -> Redactor.fingerprint(Path.rootname(segment)) <> ".ics"
      _other -> Redactor.fingerprint(segment)
    end
  end

  @doc """
  The first #{@body_excerpt_chars} characters of a response body, whitespace
  collapsed and credentials redacted, for the log line of a status the caller
  does not model. Redaction runs before the cut, so a secret straddling the
  limit cannot leave its first half behind.

  A body that is not valid text is reported as such rather than rendered: a
  binary attachment or a truncated multi-byte sequence would otherwise reach
  the log as bytes.
  """
  @spec body_excerpt(term()) :: String.t()
  def body_excerpt(body) when is_binary(body) do
    if String.valid?(body) do
      body
      |> Redactor.redact()
      |> String.slice(0, @body_excerpt_chars)
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
    else
      "(non-text body)"
    end
  end

  def body_excerpt(_other), do: ""
end
