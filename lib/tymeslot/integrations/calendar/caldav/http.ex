defmodule Tymeslot.Integrations.Calendar.CalDAV.Http do
  @moduledoc """
  CalDAV transport layer.

  Provides credential-aware wrappers for the WebDAV/CalDAV HTTP methods
  (PROPFIND, REPORT, GET, PUT, DELETE, HEAD). Encodes Basic Auth credentials,
  constructs method-specific headers, and maps raw HTTP status codes and
  transport exceptions into the typed `error_reason()` vocabulary.

  Every method maps statuses through one shared classifier (`classify/4`), so a
  status can only mean one thing across the stack. A method declares which
  statuses count as success and, via `:status_overrides`, the few whose meaning
  is genuinely its own: a DELETE is idempotent so 404 succeeds, a
  sync-collection REPORT answers 410 when its token has expired.

  This is the only module in the CalDAV stack that communicates with the HTTP
  client. All modules above it work with domain types, not `Req.Response`.
  """

  alias Tymeslot.Infrastructure.AddressFamilyFallback
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.ResponseTooLargeError
  alias Tymeslot.Infrastructure.Retry
  # Aliased as CalDAVBase to avoid shadowing Elixir's built-in Base module,
  # which is referenced by name in build_headers/3 for Base64 encoding.
  alias Tymeslot.Integrations.Calendar.CalDAV.Base, as: CalDAVBase
  alias Tymeslot.Integrations.Calendar.CalDAV.DigestAuth
  alias Tymeslot.Integrations.Calendar.CalDAV.XmlHandler
  alias Tymeslot.Integrations.Calendar.Shared.HttpLogging
  alias Tymeslot.Security.SsrfBlockedError

  require Logger

  # Statuses whose meaning is the same whichever CalDAV method produced them.
  # Anything absent is either declared a success by the calling method, given a
  # method-specific meaning via `:status_overrides`, or falls through to
  # `unexpected_status/3`.
  @status_reasons %{
    401 => :unauthorized,
    403 => :forbidden,
    404 => :not_found,
    # The URL exists but does not speak this method: a PROPFIND at a path that
    # is not DAV-mounted, or a reverse proxy answering unknown methods itself.
    # Deliberately *not* folded into `:not_found`, which is a destructive
    # sentinel elsewhere (it deletes calendar paths and local rows).
    405 => :method_not_allowed,
    408 => :timeout,
    429 => :rate_limited,
    # The shapes of a server that is down rather than one failing this
    # request: a reverse proxy in front of a dead backend, or a server in
    # maintenance mode. Kept apart from `:server_error` because the offline
    # queue reads the difference (see `CalDAV.OfflineQueue`); every other
    # caller treats the two alike.
    502 => :service_unavailable,
    503 => :service_unavailable,
    504 => :service_unavailable
  }

  # The TLS alerts that only a handshake ends in: the client would not accept
  # the server's certificate, or the two have no protocol version in common.
  # Any other alert may also close a connection that has carried a request;
  # `:handshake_failure` is one, when a server renegotiates after reading it.
  @handshake_alerts [
    :bad_certificate,
    :certificate_expired,
    :certificate_revoked,
    :certificate_unknown,
    :protocol_version,
    :unknown_ca,
    :unsupported_certificate
  ]

  @type write_error ::
          CalDAVBase.error_reason() | {:unsent, CalDAVBase.error_reason()}

  @doc """
  Performs a PROPFIND request with configurable retry logic.

  Defaults to 3 attempts for discovery operations. Pass `max_attempts: 1` to
  disable retrying. The `:body` option overrides the default propfind XML payload;
  `:depth` sets the WebDAV Depth header (default `"1"`).
  """
  @spec propfind(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  def propfind(url, username, password, opts \\ []) do
    retry_opts =
      [max_attempts: Keyword.get(opts, :max_attempts, 3)]
      |> Keyword.merge(Keyword.get(opts, :retry_opts, []))
      |> then(&CalDAVBase.retry_opts(retry_opts: &1))

    Retry.with_backoff(
      fn -> do_propfind(url, username, password, opts) end,
      retry_opts
    )
  end

  @doc """
  Performs a PROPFIND request to fetch the CTag property for a calendar.
  """
  @spec propfind_ctag(String.t(), String.t(), String.t()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  def propfind_ctag(calendar_url, username, password) do
    body = XmlHandler.build_propfind_request(properties: [:getctag])
    propfind(calendar_url, username, password, body: body, depth: "0")
  end

  @doc """
  Performs a PROPFIND request to fetch a calendar's current `DAV:sync-token`
  (RFC 6578, Section 4) without listing any of its members.
  """
  @spec propfind_sync_token(String.t(), String.t(), String.t()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  def propfind_sync_token(calendar_url, username, password) do
    body = XmlHandler.build_propfind_request(properties: [:sync_token])
    propfind(calendar_url, username, password, body: body, depth: "0")
  end

  defp do_propfind(url, username, password, opts) do
    body = Keyword.get(opts, :body, XmlHandler.build_propfind_request())
    timeout = Keyword.get(opts, :timeout, Keyword.get(opts, :discovery_timeout, 10_000))

    extra_headers = [
      {"Content-Type", "application/xml"},
      {"Depth", Keyword.get(opts, :depth, "1")}
    ]

    result =
      authed_request("PROPFIND", url, username, password, extra_headers, fn headers ->
        Config.http_client_module().request(:propfind, url, body, headers,
          receive_timeout: timeout,
          max_response_bytes: CalDAVBase.max_propfind_bytes(),
          ssrf_protect: true
        )
      end)

    case result do
      {:ok, response} -> classify(response, :propfind, url, success: 200..299)
      {:error, reason} -> handle_read_transport_error(reason, "PROPFIND")
    end
  end

  @doc """
  Performs a REPORT request for fetching calendar data (e.g., calendar-query).

  No retry logic at this level — callers that need retry wrap this function
  themselves (see `Events.fetch_events/5`).

  Options:

    * `:depth` — the WebDAV Depth header, default `"1"`; `nil` sends none. A
      sync-collection REPORT must pass `"0"`; see RFC 6578, Section 3.2.
    * `:status_overrides` — a `%{status => reason}` map applied before the
      shared table, for statuses that mean something specific to the report
      being sent (410 as an expired sync token, say). Where only the body says
      whether the status has that meaning, a function of the response in the
      reason's place answers the reason, or nil for the shared one.
    * `:max_response_bytes` — a tighter body budget than the HTTP client's
      default, for a report whose response has to be parsed whole. A body
      that exceeds it is abandoned mid-transfer and answers
      `{:error, :response_too_large}`.
  """
  @spec report(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  def report(url, username, password, body, opts \\ []) do
    depth_header =
      case Keyword.get(opts, :depth, "1") do
        nil -> []
        depth -> [{"Depth", depth}]
      end

    extra_headers = [{"Content-Type", "application/xml; charset=utf-8"} | depth_header]

    request_opts =
      opts
      |> Keyword.take([:max_response_bytes])
      |> Keyword.merge(
        receive_timeout: Keyword.get(opts, :timeout, CalDAVBase.report_timeout_ms()),
        ssrf_protect: true
      )

    result =
      authed_request("REPORT", url, username, password, extra_headers, fn headers ->
        Config.http_client_module().request(:report, url, body, headers, request_opts)
      end)

    case result do
      {:ok, response} ->
        classify(response, :report, url,
          success: 200..299,
          status_overrides: Keyword.get(opts, :status_overrides, %{})
        )

      {:error, reason} ->
        handle_read_transport_error(reason, "REPORT")
    end
  end

  @doc """
  Performs a PUT request to create or update a calendar event.

  Pass `operation: :create` to add `If-None-Match: *` preventing accidental
  overwrites. Pass `operation: :update` to add `If-Match: *` or
  `If-Match: <etag>` for conditional writes that prevent lost updates on
  concurrent edits. Pass `operation: :force_update` to send no conditional
  header at all — an unconditional overwrite.

  Pass `schedule_reply: false` to send `Schedule-Reply: F` (RFC 6638 §8.1),
  asking the server to mail nobody about the write; `CalDAV.Scheduling`
  decides which servers need it.

  Pass `report_unsent: true` to have a request that never reached the server,
  because no connection could be made or was allowed, answered with
  `{:error, {:unsent, reason}}`, apart from one whose answer was lost.
  """
  @spec put_event(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, write_error()}
  def put_event(url, username, password, ical_data, opts \\ []) do
    extra_headers = put_event_headers(opts)
    # 45s is the sweet spot for CalDAV writes: long enough that transient
    # slowness (backup running, GC pause, lock contention) completes cleanly
    # without interrupting the server mid-write, short enough that a truly
    # dead server is caught well inside the circuit breaker's 70s GenServer
    # budget. Interrupting a CalDAV write mid-flight is the main way a
    # healthy server (Radicale especially) gets wedged — orphan fcntl locks.
    # Oban workers are async, so the user never waits on this timeout.
    timeout = Keyword.get(opts, :timeout, 45_000)

    result =
      authed_request("PUT", url, username, password, extra_headers, fn headers ->
        Config.http_client_module().put(url, ical_data, headers,
          receive_timeout: timeout,
          ssrf_protect: true
        )
      end)

    case result do
      {:ok, response} ->
        classify(response, :put, url,
          success: [200, 201, 204],
          # RFC 7232 reserves 412 for a failed precondition, but some CalDAV
          # servers answer a conditional PUT with 409 instead — including
          # servers that reject the conditional form outright rather than
          # evaluating it. Kept distinct from :precondition_failed so the
          # caller can tell "the condition did not hold" from "this server
          # will not honour the condition".
          status_overrides: %{409 => :conditional_not_supported, 412 => :precondition_failed}
        )

      {:error, reason} ->
        handle_write_transport_error(reason, opts)
    end
  end

  @doc """
  Performs a DELETE request to remove a calendar event.

  A 404 response is treated as success — deletes are idempotent.

  Pass `if_match: etag` to delete only the version that ETag names; a
  resource changed since is left in place and answered with
  `{:error, :precondition_failed}`.

  Takes `schedule_reply: false` and `report_unsent: true` as `put_event/5`
  does.
  """
  @spec delete_event(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, write_error()}
  def delete_event(url, username, password, opts \\ []) do
    # Matches put_event — see the note there for rationale.
    timeout = Keyword.get(opts, :timeout, 45_000)

    extra_headers =
      case Keyword.get(opts, :if_match) do
        nil -> []
        etag -> [{"If-Match", if_match_value(etag)}]
      end ++ schedule_reply_headers(opts)

    result =
      authed_request("DELETE", url, username, password, extra_headers, fn headers ->
        Config.http_client_module().delete(url, headers,
          receive_timeout: timeout,
          ssrf_protect: true
        )
      end)

    case result do
      {:ok, response} ->
        # 404 counts as success — the event may already be gone.
        classify(response, :delete, url,
          success: [200, 204, 404],
          status_overrides: %{412 => :precondition_failed}
        )

      {:error, reason} ->
        handle_write_transport_error(reason, opts)
    end
  end

  @doc """
  Performs a GET request for a single calendar object resource.

  Answers with the server's current iCalendar document and, in the response
  headers, the ETag that identifies it — the pair a property-level patch has
  to be applied to, since patching anything older would revert whatever
  changed on the server in between.

  Unlike DELETE, a 404 is an error here (`:not_found`), and so is a 410
  (`:gone`): the caller is asking whether the event exists.
  """
  @spec get_event(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  def get_event(url, username, password, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 30_000)

    result =
      authed_request("GET", url, username, password, [], fn headers ->
        Config.http_client_module().get(url, headers,
          receive_timeout: timeout,
          ssrf_protect: true
        )
      end)

    case result do
      {:ok, response} ->
        classify(response, :get, url, success: [200], status_overrides: %{410 => :gone})

      {:error, reason} ->
        handle_read_transport_error(reason, :get)
    end
  end

  @doc """
  Performs a HEAD request to retrieve current headers (e.g., ETag) for an event.
  """
  @spec head_event(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  def head_event(url, username, password, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 30_000)

    result =
      authed_request("HEAD", url, username, password, [], fn headers ->
        Config.http_client_module().head(url, headers,
          receive_timeout: timeout,
          ssrf_protect: true
        )
      end)

    case result do
      {:ok, response} ->
        classify(response, :head, url, success: [200, 204], status_overrides: %{410 => :gone})

      {:error, _error_reason} ->
        {:error, :network_error}
    end
  end

  # Private helpers

  # One status vocabulary for every CalDAV method. `:success` declares the
  # statuses this method treats as a result, `:status_overrides` the few whose
  # meaning is method-specific; everything else resolves through the shared
  # table so no method can quietly grow its own dialect.
  @spec classify(Req.Response.t(), atom(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, CalDAVBase.error_reason()}
  defp classify(%Req.Response{status: status} = response, method, url, opts) do
    cond do
      status in Keyword.fetch!(opts, :success) -> {:ok, response}
      reason = overriding_reason(response, opts) -> {:error, reason}
      is_map_key(@status_reasons, status) -> {:error, Map.fetch!(@status_reasons, status)}
      status >= 500 -> {:error, :server_error}
      true -> {:error, unexpected_status(response, method, url)}
    end
  end

  defp overriding_reason(%Req.Response{status: status} = response, opts) do
    case opts |> Keyword.get(:status_overrides, %{}) |> Map.get(status) do
      read when is_function(read, 1) -> read.(response)
      reason -> reason
    end
  end

  # The server's own explanation is the only thing that makes an unmodelled
  # status diagnosable: a bare 415 covers a dozen causes, and the body says
  # which one. Without the excerpt the failure reaches the operator as a status
  # code and nothing else.
  defp unexpected_status(%Req.Response{status: status, body: body}, method, url) do
    Logger.warning("CalDAV request returned an unhandled status",
      method: method,
      url: HttpLogging.loggable_url(url, include_path: true),
      status: status,
      body: HttpLogging.body_excerpt(body, url)
    )

    {:unexpected_status, status}
  end

  # Every CalDAV request goes out with Basic credentials. A server that answers
  # 401 with a Digest challenge gets exactly one retry carrying the computed
  # Digest response, and the caller sees only the second answer.
  #
  # This is not a niche path: Baikal ships `dav_auth_type: Digest` as its
  # default and SabreDAV refuses a Basic header outright in that mode, so
  # without this a stock Baikal install is unreachable however correct the
  # credentials are. See `CalDAV.DigestAuth` for what the challenge may name.
  #
  # `http_method` is the uppercase method as it goes on the wire; it is hashed
  # into the digest credentials, so it must match the request `send` performs.
  @spec authed_request(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          list(),
          (list() -> result)
        ) :: result
        when result: {:ok, Req.Response.t()} | {:error, Exception.t()}
  defp authed_request(http_method, url, username, password, extra_headers, send) do
    case send.(build_headers(username, password, extra_headers)) do
      {:ok, %Req.Response{status: 401} = response} ->
        retry_with_digest(response, http_method, url, username, password, extra_headers, send)

      result ->
        result
    end
  end

  defp retry_with_digest(response, http_method, url, username, password, extra_headers, send) do
    case DigestAuth.build_authorization(response, http_method, url, username, password) do
      {:ok, authorization} ->
        send.([authorization | extra_headers])

      # No Digest challenge at all: an ordinary rejected-credentials 401 from a
      # Basic-auth server. The original response carries the right meaning.
      :none ->
        {:ok, response}

      # The server does want Digest, but named something this client cannot
      # compute. The account owner will see the generic credentials message, so
      # the specific cause has to reach the operator here or nowhere.
      {:unsupported, detail} ->
        Logger.warning(
          "CalDAV server requires a Digest challenge Tymeslot cannot answer",
          method: http_method,
          url: HttpLogging.loggable_url(url, include_path: true),
          detail: detail
        )

        {:ok, response}
    end
  end

  defp build_headers(username, password, additional_headers)
       when is_binary(username) and is_binary(password) do
    # Base.encode64 here refers to Elixir's standard Base module, not
    # Tymeslot.Integrations.Calendar.CalDAV.Base (which is aliased as CalDAVBase).
    auth_header = {"Authorization", "Basic " <> Base.encode64("#{username}:#{password}")}
    [auth_header | additional_headers]
  end

  defp build_headers(_username, _password, _additional_headers) do
    raise ArgumentError, "CalDAV credentials must be non-nil binaries"
  end

  defp put_event_headers(opts) do
    add_conditional_headers([{"Content-Type", "text/calendar; charset=utf-8"}], opts) ++
      schedule_reply_headers(opts)
  end

  defp schedule_reply_headers(opts) do
    if Keyword.get(opts, :schedule_reply, true), do: [], else: [{"Schedule-Reply", "F"}]
  end

  defp add_conditional_headers(headers, opts) do
    case Keyword.get(opts, :operation) do
      :update ->
        case Keyword.get(opts, :if_match) do
          nil -> headers ++ [{"If-Match", "*"}]
          etag -> headers ++ [{"If-Match", if_match_value(etag)}]
        end

      # Unconditional overwrite: no If-Match at all. Used by the :keep_local
      # conflict policy, whose contract is "force the local version through",
      # and as the fallback when a server rejects the conditional form itself.
      :force_update ->
        headers

      :create ->
        headers ++ [{"If-None-Match", "*"}]

      _operation ->
        headers
    end
  end

  # `If-Match` takes a *quoted* entity-tag (RFC 9110 section 8.8.3). Cached
  # ETags reach us with the quotes already stripped, since
  # `EventProcessor.clean_etag/1` removes them so the same tag compares equal
  # however a server spells it, so they have to be re-quoted here. Sending the
  # bare token instead is a malformed precondition the server can only reject,
  # and the rejection arrives as a 412: indistinguishable from a genuine
  # conflict, so the write is dropped and the organiser is told their change
  # was reverted. Idempotent, so a caller holding a tag still in wire form (the
  # HEAD probe and the read-back both return the raw header) is unaffected, and
  # a weak tag keeps its prefix.
  defp if_match_value("*"), do: "*"

  defp if_match_value(etag) when is_binary(etag) do
    case String.trim(etag) do
      "W/" <> tag -> "W/" <> quote_entity_tag(tag)
      tag -> quote_entity_tag(tag)
    end
  end

  defp quote_entity_tag(tag), do: ~s("#{String.trim(tag, ~s("))}")

  defp handle_read_transport_error(%Mint.TransportError{reason: :timeout}, _method),
    do: {:error, :timeout}

  defp handle_read_transport_error(%Req.TransportError{reason: :timeout}, _method),
    do: {:error, :timeout}

  defp handle_read_transport_error(%Mint.HTTPError{reason: :timeout}, _method),
    do: {:error, :timeout}

  # The HTTP client abandoned the body at its byte budget. Not a network
  # failure: the server answered, and would answer the same way again.
  defp handle_read_transport_error(%ResponseTooLargeError{}, _method),
    do: {:error, :response_too_large}

  defp handle_read_transport_error(reason, method) do
    Logger.debug("CalDAV read network error", method: method, reason: LogFormat.reason(reason))
    {:error, :network_error}
  end

  defp handle_write_transport_error(%Mint.TransportError{reason: :timeout}, _opts),
    do: write_timeout_error()

  defp handle_write_transport_error(%Req.TransportError{reason: :timeout}, _opts),
    do: write_timeout_error()

  defp handle_write_transport_error(%Mint.HTTPError{reason: :timeout}, _opts),
    do: write_timeout_error()

  defp handle_write_transport_error(error, opts) do
    Logger.debug("CalDAV PUT/DELETE network error", reason: LogFormat.reason(error))

    if Keyword.get(opts, :report_unsent, false) and unsent?(error),
      do: {:error, {:unsent, :network_error}},
      else: {:error, :network_error}
  end

  defp unsent?(%SsrfBlockedError{}), do: true

  defp unsent?(%{reason: {:tls_alert, {alert, _details}}}), do: alert in @handshake_alerts
  defp unsent?(error), do: AddressFamilyFallback.never_connected?({:error, error})

  defp write_timeout_error do
    Logger.warning(
      "CalDAV server did not respond within the write timeout. The server is " <>
        "likely stuck, overloaded, or blocked on a stale lock — check the " <>
        "server's logs and restart it if the condition persists."
    )

    {:error, :server_unresponsive}
  end
end
