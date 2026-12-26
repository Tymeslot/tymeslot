defmodule Tymeslot.Integrations.Calendar.Ics.Feed do
  @moduledoc """
  Fetches and parses a published iCalendar feed.

  The network half of the `ics_url` provider, kept separate from
  `Tymeslot.Integrations.Calendar.Ics.Provider` because it is the only part
  that touches the outside world: the provider's own read path serves the
  local event cache, and only the sync worker and the connection test come
  through here.

  Feed URLs are supplied by the user and point at hosts we know nothing
  about, so every request is SSRF-guarded, capped in size and in time, and
  limited to two redirect hops — each hop revalidated in turn, since
  `HTTPClient` disables Req's automatic redirect following precisely so a
  public host cannot bounce us onto an internal address, and each held to the
  integration port rule.
  Where each hop points is resolved by
  `Tymeslot.Infrastructure.RedirectLocation`, shared with the other two
  subsystems that follow redirects by hand.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Req.Response
  alias Req.TransportError
  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.RedirectLocation
  alias Tymeslot.Infrastructure.RequestDeadline
  alias Tymeslot.Infrastructure.ResponseTooLargeError
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.Ics.FeedText
  alias Tymeslot.Security.SsrfBlockedError

  # Published calendars are whole-account exports with no date-range
  # parameter, so the only bound on what a feed returns is this one. 10 MB is
  # roughly a decade of a busy diary; anything larger is a misconfiguration or
  # a deliberate attempt to exhaust memory, and both deserve the same answer.
  @max_feed_bytes 10 * 1024 * 1024

  @max_redirects 2

  # How long a publisher may stay silent.
  @receive_timeout_ms 30_000

  # How long reading a feed may take, every redirect included: a publisher that
  # generates the largest feed accepted for half a minute can then send it at
  # under 1 Mbit/s. A sync holds a slot of the queue that also writes bookings
  # to calendars, so it cannot wait for one that only trickles. Read at
  # runtime, so a test can lower it instead of waiting it out.
  @default_fetch_timeout_ms 120_000

  @redirect_statuses [301, 302, 303, 307, 308]

  @typedoc """
  What tells whether a feed changed since it was last read: the publisher's
  own validators, sent back on the next request, and a digest of the body as it
  was sent for a publisher that ignores them.
  """
  @type validator :: %{
          etag: String.t() | nil,
          last_modified: String.t() | nil,
          digest: binary()
        }

  @typedoc """
  Why a feed could not be read. `:unauthorised` is the one the sync worker
  treats as terminal: a feed URL that starts refusing us is revoked or
  rotated, and no amount of retrying brings it back. `:busy` says nothing
  about the feed: other large calendars were being read on this node, and the
  worker waits its turn again.
  """
  @type error ::
          :unauthorised
          | :not_found
          | :too_large
          | :invalid_ics
          | :busy
          | :too_many_redirects
          | :missing_url
          | {:http_status, pos_integer()}
          | {:transport, term()}
          | {:blocked, term()}

  @doc """
  Fetches `url` and parses it as iCalendar, returning raw parser events, and
  those that could not be read (`parse/1`).

  The events are the same shape `ICalParser` produces for CalDAV payloads, so
  `Tymeslot.Integrations.Calendar.ICalNormaliser` turns them into
  `CalendarEvent` structs without a feed-specific branch.

  Each redirect is held to the integration port rule unless
  `redirect_port_rule_exempt: true` is given, for a subscription saved before
  the rule (`CalendarIntegrationSchema`'s `redirect_port_rule_exempt`). Every
  hop is checked against private addresses either way.
  """
  @spec fetch_events(String.t(), keyword()) :: {:ok, [map()], [map()]} | {:error, error()}
  def fetch_events(url, opts \\ []) when is_binary(url) do
    with {:ok, response} <- fetch(url, opts) do
      parse(response)
    end
  end

  @doc """
  `fetch_events/2` for a feed read before: `:not_modified`, with nothing
  parsed, when the feed is still the one `validator` describes. The publisher
  says so with a 304, or sends the same body again.

  Otherwise returns the document, for `parse/1`, with the validator to pass
  next time. `nil` fetches the feed in full.
  """
  @spec fetch_if_changed(String.t(), validator() | nil, keyword()) ::
          {:ok, Response.t(), validator()} | :not_modified | {:error, error()}
  def fetch_if_changed(url, validator, opts \\ []) when is_binary(url) do
    opts = Keyword.put(opts, :validator, validator)

    case fetch(url, opts) do
      {:ok, response} -> if_changed(response, validator)
      # Only an answer to our own conditions says the feed we hold is current.
      {:error, {:http_status, 304}} when validator != nil -> :not_modified
      {:error, reason} -> {:error, reason}
    end
  end

  defp if_changed(response, validator) do
    current = validator(response)

    if validator != nil and current.digest == validator.digest,
      do: :not_modified,
      else: {:ok, response, current}
  end

  defp validator(%Response{body: body} = response) do
    %{
      etag: header(response, "etag"),
      last_modified: header(response, "last-modified"),
      digest: :crypto.hash(:sha256, body)
    }
  end

  defp header(response, name), do: response |> Response.get_header(name) |> List.first()

  @doc """
  Whether the feed behind `url` answers, without reading it: the transfer
  stops at the first chunk of the body. A GET rather than a HEAD, which some
  publishers refuse for a feed they serve.
  """
  @spec probe(String.t(), keyword()) :: :ok | {:error, error()}
  def probe(url, opts \\ []) when is_binary(url) do
    opts = Keyword.put(opts, :into, fn {:data, _chunk}, acc -> {:halt, acc} end)

    with {:ok, _response} <- fetch(url, opts), do: :ok
  end

  @doc """
  Rewrites the `webcal://` scheme every calendar vendor hands out in its
  "subscribe" UI to `https://`, regardless of casing (`WebCal://`,
  `WEBCAL://`, ...) or surrounding whitespace. Anything else is returned
  trimmed but otherwise untouched.
  """
  @spec normalise_url(String.t()) :: String.t()
  def normalise_url(url) do
    trimmed = String.trim(url)

    case String.split(trimmed, "://", parts: 2) do
      [scheme, rest] ->
        if String.downcase(scheme) == "webcal", do: "https://" <> rest, else: trimmed

      _no_scheme ->
        trimmed
    end
  end

  @doc "The largest feed body this module will accept, in bytes."
  @spec max_feed_bytes() :: pos_integer()
  def max_feed_bytes, do: @max_feed_bytes

  @doc """
  User-facing copy for a fetch failure.

  Lives here, next to the error type it describes, so the connect form and
  the sync worker say the same thing about the same failure instead of
  drifting into two vocabularies for one problem.
  """
  @spec error_message(error()) :: String.t()
  def error_message({:http_status, status}),
    do:
      dgettext(
        "integrations_calendar",
        "The calendar feed returned HTTP %{status}.",
        status: status
      )

  def error_message(reason),
    do: Gettext.dgettext(TymeslotWeb.Gettext, "integrations_calendar", msgid(reason))

  @doc """
  The sentence a failed subscription sync stores on the integration
  (`sync_error`), which the integration card shows while syncs keep failing.

  Every answer is a fixed msgid, left untranslated: the card translates the
  stored English, in the viewer's locale, by
  looking it up as one, so text built from the reason could never be
  translated, and an exception's own text is not written for the owner (the
  worker logs it). That is why the status is left out here while
  `error_message/1` names it for the connect form, which shows it at once.
  A rescued exception, the guarded empty-feed refusal and a run stopped at its
  time limit are outside the fetch vocabulary, so each gets a sentence of its own.
  """
  @spec sync_error_message(
          error()
          | :empty_feed_with_populated_cache
          | :took_too_long
          | Exception.t()
        ) :: String.t()
  def sync_error_message(exception) when is_exception(exception) do
    dgettext_noop(
      "integrations_calendar",
      "Calendar subscription sync failed while saving a fetched event. Tymeslot will try again on the next sync."
    )
  end

  def sync_error_message({:http_status, _status}),
    do: dgettext_noop("integrations_calendar", "The calendar feed returned an error.")

  def sync_error_message(:empty_feed_with_populated_cache) do
    dgettext_noop(
      "integrations_calendar",
      "The calendar feed came back empty, but the cache still holds previously synced events. Keeping the cache in place and retrying rather than emptying your diary."
    )
  end

  def sync_error_message(:took_too_long) do
    dgettext_noop(
      "integrations_calendar",
      "Reading that calendar feed took too long, so Tymeslot stopped. It will try again on the next sync. If this keeps happening, subscribe to a calendar with fewer events."
    )
  end

  def sync_error_message(reason), do: msgid(reason)

  # The fixed sentence for each failure, untranslated (see `sync_error_message/1`).
  defp msgid(:unauthorised),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar feed rejected the link. It may have been revoked or reset."
      )

  defp msgid(:not_found),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar feed URL returned 404. Check that the link is complete and still published."
      )

  defp msgid(:invalid_ics),
    do:
      dgettext_noop(
        "integrations_calendar",
        "That URL did not return a calendar feed. Make sure it points at an .ics file."
      )

  defp msgid(:too_large),
    do: dgettext_noop("integrations_calendar", "That calendar feed is too large to process.")

  # This node's own load, nothing about the feed.
  defp msgid(:busy),
    do:
      dgettext_noop(
        "integrations_calendar",
        "Tymeslot is busy reading other large calendars. Please try again in a moment."
      )

  defp msgid(:too_many_redirects),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar feed redirected too many times."
      )

  defp msgid(:missing_url),
    do: dgettext_noop("integrations_calendar", "Enter the calendar feed URL.")

  defp msgid({:blocked, :port}),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar feed redirects to a port Tymeslot does not connect to. Tymeslot only follows a feed's redirects to the usual web ports."
      )

  defp msgid({:blocked, _reason}),
    do:
      dgettext_noop(
        "integrations_calendar",
        "That URL points at a blocked address and cannot be reached."
      )

  defp msgid(_reason),
    do:
      dgettext_noop(
        "integrations_calendar",
        "Could not reach the calendar feed. Check the URL and try again."
      )

  defp fetch(url, opts) do
    timeout_ms = AppEnv.get_env(:tymeslot, :ics_feed_timeout_ms, @default_fetch_timeout_ms)
    opts = Keyword.put(opts, :deadline, RequestDeadline.start(timeout_ms))

    fetch_body(normalise_url(url), opts, @max_redirects)
  end

  defp fetch_body(_url, _opts, redirects_left) when redirects_left < 0 do
    {:error, :too_many_redirects}
  end

  defp fetch_body(url, opts, redirects_left) do
    case RequestDeadline.timeouts(opts[:deadline], @receive_timeout_ms) do
      {:ok, timeouts} -> send_request(url, opts, timeouts, redirects_left)
      {:error, :timeout} -> {:error, {:transport, %TransportError{reason: :timeout}}}
    end
  end

  defp send_request(url, opts, timeouts, redirects_left) do
    request_opts =
      opts
      |> Keyword.take([:ssrf_allow_private, :into])
      |> Keyword.merge(timeouts)
      |> Keyword.put(:ssrf_protect, true)
      |> Keyword.put(:max_response_bytes, @max_feed_bytes)

    case Config.http_client_module().get(
           url,
           [
             {"accept", "text/calendar, text/plain;q=0.9, */*;q=0.8"}
             | conditions(opts[:validator])
           ],
           request_opts
         ) do
      {:ok, %Response{} = response} ->
        handle_response(response, url, opts, redirects_left)

      {:error, %ResponseTooLargeError{}} ->
        {:error, :too_large}

      {:error, %SsrfBlockedError{reason: reason}} ->
        {:error, {:blocked, reason}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp conditions(nil), do: []

  defp conditions(%{etag: etag, last_modified: last_modified}) do
    Enum.reject(
      [{"if-none-match", etag}, {"if-modified-since", last_modified}],
      fn {_name, value} -> is_nil(value) end
    )
  end

  defp handle_response(%{status: status} = response, _url, _opts, _redirects_left)
       when status in 200..299 do
    within_size_limit(response)
  end

  defp handle_response(%{status: status, headers: headers}, url, opts, redirects_left)
       when status in @redirect_statuses do
    case next_hop(headers, url, opts) do
      {:error, {:port, _message}} -> {:error, {:blocked, :port}}
      # A 3xx whose Location is missing or not a plain HTTP target is reported
      # as the status it was, not as a redirect we silently gave up on.
      {:error, _unfollowable} -> {:error, {:http_status, status}}
      {:ok, target} -> fetch_body(target, opts, redirects_left - 1)
    end
  end

  defp handle_response(%{status: status}, _url, _opts, _redirects_left)
       when status in [401, 403],
       do: {:error, :unauthorised}

  defp handle_response(%{status: 404}, _url, _opts, _redirects_left),
    do: {:error, :not_found}

  defp handle_response(%{status: status}, _url, _opts, _redirects_left),
    do: {:error, {:http_status, status}}

  # The private-address opt-out the request ran under, when the caller set one.
  defp next_hop(headers, url, opts) do
    if Keyword.get(opts, :redirect_port_rule_exempt, false),
      do: RedirectLocation.next_url(headers, url),
      else: RedirectLocation.next_integration_url(headers, url, port_rule_opts(opts))
  end

  defp port_rule_opts(opts) do
    case Keyword.fetch(opts, :ssrf_allow_private) do
      {:ok, allow_private} -> [allow_private: allow_private]
      :error -> []
    end
  end

  # The transfer itself is capped at `@max_feed_bytes` by the HTTP client, which
  # aborts at the chunk that crosses the budget. This second check costs nothing
  # and keeps the limit honest for a client that hands back a whole body anyway.
  defp within_size_limit(%{body: body} = response) when is_binary(body) do
    if byte_size(body) > @max_feed_bytes do
      {:error, :too_large}
    else
      {:ok, response}
    end
  end

  defp within_size_limit(_response), do: {:error, :invalid_ics}

  @doc """
  The events of a feed `fetch_if_changed/3` fetched, and those that could not
  be read (`ICalParser.parse_with_skipped/1`).

  An event without a UID is among the first when its start can be read. RFC 5545
  §3.8.4.7 requires one, but a feed is only read, so all a UID does here is tell
  its events apart from one refresh to the next, and one made from the event
  itself does that.

  So does one made for each of several events published under one UID, which
  would otherwise be taken for one event and leave the times of the others open
  for booking. Those are the events that neither repeat nor replace a date of a
  series, and start at different times; none of them keeps the UID, as it names
  no single one. A series does: its dates are told apart by their own starts,
  and its changed dates are found by it. Those that start at the same time are
  copies of one event, reduced to one by `CalendarEvent.unique_copies/2`.

  An event's UID changes as others come to share it or cease to, so it names the
  other one in `:_former_uid`, for what is kept by it to follow
  (`FormerUidQueries`): the published UID where it has a made one, and the made
  one where that is among `cached_uids`, those its feed's rows are cached under
  (`made_uid_prefix/0`). One with a made UID also keeps the published one in
  `:published_uid`, which its cached row is found by when a later read can make
  nothing of the event.
  """
  @spec parse(Response.t(), MapSet.t(String.t())) ::
          {:ok, [map()], [map()]} | {:error, error()}
  def parse(%Response{body: body} = response, cached_uids \\ MapSet.new()) do
    case body
         |> FeedText.clean(header(response, "content-type"))
         |> ICalParser.parse_document() do
      {:ok, events, skipped} ->
        {nameless, unreadable} = Enum.split_with(skipped, & &1.start_time)
        {:ok, tell_apart(events, cached_uids) ++ Enum.map(nameless, &put_uid/1), unreadable}

      {:error, reason} when reason in [:too_large, :busy] ->
        {:error, reason}

      {:error, reason} ->
        Logger.warning("Subscribed calendar feed did not parse as iCalendar",
          reason: LogFormat.reason(reason)
        )

        {:error, :invalid_ics}
    end
  end

  defp tell_apart(events, cached_uids) do
    {singles, others} = Enum.split_with(events, &single?/1)

    kept =
      singles
      |> CalendarEvent.unique_copies(&Expansion.with_timed_end/1)
      |> Map.new(&{slot(&1), &1})

    sharing = Enum.frequencies_by(kept, fn {{uid, _start}, _event} -> uid end)

    # In the order of the feed.
    singles =
      for slot <- singles |> Enum.map(&slot/1) |> Enum.uniq(),
          event = Map.fetch!(kept, slot),
          do: put_own_uid(event, sharing[event.uid] > 1, cached_uids)

    others ++ singles
  end

  defp single?(event), do: not (Expansion.override?(event) or Expansion.series?(event))

  # The start alone is added to the UID, so that an event keeps its own when its
  # title or its length changes.
  defp slot(event), do: {event.uid, event.start_time}

  defp put_own_uid(event, true, _cached_uids),
    do:
      Map.merge(event, %{
        uid: made_uid(slot(event)),
        _former_uid: event.uid,
        published_uid: event.uid
      })

  defp put_own_uid(event, false, cached_uids) do
    with false <- Enum.empty?(cached_uids),
         made = made_uid(slot(event)),
         true <- made in cached_uids do
      Map.put(event, :_former_uid, made)
    else
      _never_shared -> event
    end
  end

  @made_uid_prefix "tymeslot-feed-event-"

  # Two events alike in all of these take the same time in the same way, so
  # they may share a UID and become one. One written for a date of a series has
  # a UID no series has, and so stands on its own.
  @identifying [
    :start_time,
    :end_time,
    :recurrence_rule,
    :rdates,
    :exdates,
    :summary,
    :location,
    :status,
    :transparency
  ]

  defp put_uid(event), do: %{event | uid: made_uid(Map.take(event, @identifying))}

  defp made_uid(identity) do
    content = :erlang.term_to_binary(identity, [:deterministic])
    digest = Base.encode16(:crypto.hash(:sha256, content), case: :lower)

    @made_uid_prefix <> digest
  end

  @doc "What every UID made for an event of a feed begins with."
  @spec made_uid_prefix() :: String.t()
  def made_uid_prefix, do: @made_uid_prefix
end
