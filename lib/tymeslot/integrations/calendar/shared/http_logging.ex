defmodule Tymeslot.Integrations.Calendar.Shared.HttpLogging do
  @moduledoc """
  Redaction helpers shared by the calendar transports' log lines.

  A URL on these paths is one the user typed or one a server handed back.
  Either can carry credentials in its userinfo, and its host and path name the
  customer's own server and account; a response body on them is mailbox
  content, and may repeat those names. Both are reduced here rather than in
  each transport, because a hardening fix applied to one copy of a redaction
  helper silently misses the other, and the copy that missed it is the one
  that leaks.
  """

  alias Tymeslot.Infrastructure.Logging.{EmailMasker, HostLabel, OutboundPath, Redactor}

  # Enough of an unmodelled error body to carry the server's explanation (they
  # answer 4xx with a short XML or plain-text sentence) without pouring a whole
  # response into the logs.
  @body_excerpt_chars 500

  # How much of the body is masked before that cut: enough that masking, which
  # shortens the text, still leaves the excerpt full, and little enough that a
  # large body costs nothing.
  @body_masked_chars 5_000

  # Below this a path segment may be an ordinary word of the server's sentence.
  @min_free_segment_chars 5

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

  defp loggable_segment(""), do: ""

  # The extension is kept because it tells an event from a collection.
  defp loggable_segment(segment) do
    cond do
      OutboundPath.structural_segment?(segment) -> segment
      Path.extname(segment) == ".ics" -> Redactor.fingerprint(Path.rootname(segment)) <> ".ics"
      true -> Redactor.fingerprint(segment)
    end
  end

  @doc """
  The first #{@body_excerpt_chars} characters of the body answering a request
  to `url`, whitespace collapsed, for the log line of a status the caller does
  not model.

  Credentials are redacted and email addresses masked, and where the server
  repeats the request's host or the customer's part of its path, those read as
  the labels `loggable_url/2` gives them. All of it runs before the cut, so a
  name straddling the limit cannot leave its first half behind.

  A body that is not valid text is reported as such rather than rendered: a
  binary attachment or a truncated multi-byte sequence would otherwise reach
  the log as bytes.
  """
  @spec body_excerpt(term(), String.t()) :: String.t()
  def body_excerpt(body, url) when is_binary(body) do
    if String.valid?(body) do
      uri = URI.parse(url)

      body
      |> Redactor.redact()
      |> String.slice(0, @body_masked_chars)
      |> label_segments(uri.path)
      |> EmailMasker.mask_emails()
      |> label_host(uri.host)
      |> String.slice(0, @body_excerpt_chars)
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
    else
      "(non-text body)"
    end
  end

  def body_excerpt(_other, _url), do: ""

  # Longest first, so a segment that contains another is replaced whole.
  defp label_segments(text, nil), do: text

  defp label_segments(text, path) do
    path
    |> String.split("/")
    |> Enum.reject(&OutboundPath.structural_segment?/1)
    |> Enum.map(&String.replace_suffix(&1, ".ics", ""))
    |> Enum.filter(&(&1 != "" and String.valid?(&1)))
    |> Enum.uniq()
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.reduce(text, fn segment, acc ->
      Regex.replace(segment_pattern(segment), acc, Redactor.fingerprint(segment))
    end)
  end

  # A segment is matched as a whole word, in the URL's spelling and in the
  # decoded and encoded ones. A short one can be an ordinary word (`cal`,
  # `user`), so it counts only where a slash or a quote sets it apart.
  defp segment_pattern(segment) do
    decoded = decode(segment)

    spellings =
      [segment, decoded, URI.encode(decoded, &URI.char_unreserved?/1)]
      |> Enum.uniq()
      |> Enum.map_join("|", &Regex.escape/1)

    before =
      if String.length(decoded) < @min_free_segment_chars,
        do: "(?<=[/'\"]|%2F)",
        else: "(?:(?<![[:alnum:]])|(?<=%[0-9A-F]{2}))"

    Regex.compile!("#{before}(?:#{spellings})(?![[:alnum:]])", "iu")
  end

  # An escape can stand for a byte that is no text on its own.
  defp decode(segment) do
    decoded = URI.decode(segment)
    if String.valid?(decoded), do: decoded, else: segment
  end

  defp label_host(text, host) when host in [nil, ""], do: text

  defp label_host(text, host),
    do: Regex.replace(~r/#{Regex.escape(host)}/iu, text, HostLabel.label(host))
end
