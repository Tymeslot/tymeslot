defmodule Tymeslot.Infrastructure.Logging.OutboundPath do
  @moduledoc """
  What a log line keeps of the path of a request Tymeslot sent.

  `PathMasker` masks what looks like a credential and keeps the rest, which
  suits our own routes, whose words we chose. The path of an outbound request
  is chosen elsewhere: a calendar's name, a room code or a short account name
  has no shape that gives it away. So here a segment is kept only when it is
  known to be harmless, and is `:id` otherwise. Losing a segment costs a little
  detail; keeping the wrong one writes a customer's identity, or a link that
  works like a password, to disk.

    * On an API every deployment calls (Google, Microsoft Graph, Stripe, the
      hosts `HostLabel` names), a segment that reads like a route word
      (`calendarView`, `access_token`, `v1.0`) is kept, unless `PathMasker`
      would mask it too.
    * On any other server, and on a CalDAV service, whose paths hold account
      and calendar names, only the segments every installation shares are kept
      (`structural_segment?/1`).
    * A fetched calendar file has no path at all: the address of a private
      calendar feed is itself the key to it.
  """

  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Infrastructure.Logging.PathMasker

  @mask ":id"

  # Segments that say which part of a CalDAV, Exchange, Nextcloud or MiroTalk
  # server was asked for and are the same on every installation.
  @structural_segments ~w(
    .well-known cal.php caldav calendar calendars dav dav.php home principals
    public-calendars remote.php users webdav
    EWS Exchange.asmx
    ocs v2.php apps spreed cloud capabilities room webinar lobby
    api v1 v4 meeting
  )

  @caldav_domain ".icloud.com"
  @caldav_hosts ~w(dav.mailbox.org)

  # Lower-case words joined by `_`, camel case or dots, with the digit a
  # version or `oauth2` ends in: `calendarView`, `chat.postMessage`, `v1.0`.
  # Ids carry digits, dashes or runs of capitals.
  @route_word ~r/\A[a-z]+(?:_[a-z]+|[A-Z][a-z]+)*\d?(?:\.(?:\d|[a-z]+(?:[A-Z][a-z]+)*\d?))*\z/

  @doc """
  The path of `uri`, requested with `method`, as a log line may carry it, or
  nil when there is none or it must not be logged.

      iex> uri = URI.parse("https://graph.microsoft.com/v1.0/me/events/AAMkAGI2")
      iex> Tymeslot.Infrastructure.Logging.OutboundPath.loggable("get", uri)
      "/v1.0/me/events/:id"
  """
  @spec loggable(String.t(), URI.t()) :: String.t() | nil
  def loggable(_method, %URI{path: nil}), do: nil

  def loggable(method, %URI{path: path, host: host}) do
    if calendar_file_fetch?(method, path),
      do: nil,
      else: mask(path, api_host?(host))
  end

  @doc """
  Whether `segment` names a part of the server software rather than anything
  of the customer's.
  """
  @spec structural_segment?(String.t()) :: boolean()
  def structural_segment?(segment), do: segment in @structural_segments

  defp calendar_file_fetch?(method, path),
    do: String.downcase(method) in ["get", "head"] and path =~ ~r/\.ics\/*\z/i

  defp mask(path, api_host?) do
    segments = String.split(path, "/")

    [nil | segments]
    |> Enum.zip(segments)
    |> Enum.map_join("/", fn {previous, segment} ->
      if keep?(segment, previous, api_host?), do: segment, else: @mask
    end)
  end

  defp keep?("", _previous, _api_host?), do: true

  # Google's calendar ids follow `calendars`, and one can be a plain word.
  defp keep?(_segment, "calendars", true), do: false

  defp keep?(segment, _previous, true),
    do:
      structural_segment?(segment) or
        (segment =~ @route_word and not PathMasker.capability?(segment))

  defp keep?(segment, _previous, false), do: structural_segment?(segment)

  defp api_host?(host) when host in [nil, ""], do: false

  defp api_host?(host) do
    host = String.downcase(host)

    HostLabel.label(host) == host and host not in @caldav_hosts and
      not String.ends_with?(host, @caldav_domain)
  end
end
